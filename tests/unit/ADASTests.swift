import XCTest
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
@testable import GalaxyBluetooth

// Everything here is invented: places in the open sea, straight made-up roads and made-up keys. The two golden packets are the ones
// in the plan and in the comma plugin's tests, so both sides agree on every byte. These tests use no UIKit or Mapbox, and also run on Linux.

private extension Data {
    init(digits: String) {
        var bytes: [UInt8] = [], text = Substring(digits)
        while !text.isEmpty { bytes.append(UInt8(text.prefix(2), radix: 16)!); text = text.dropFirst(2) }
        self.init(bytes)
    }
}

private enum Golden {
    static let pairingKey = Data(digits: "000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f")
    static let packet = Data(digits: "5350414401f1020140e20100d00715cd5b074f9721c5393000000200060012002800500096001801e5ccb400b600be00cd00f00036014cff4eff56ff65ff88ffceff022100de0d14006afff9003d02c90498fe2800ff004c1dfa00aa056400787878780028507878780104009600")
    static let keyPacket = Data(digits: "535041450102a0a1a2a3a4a5a6a7a8a9aaabacadaeaf14b5771115325c27aea501ff55230033df3bfcbc4d81577710678ec0b494ac0cde5362e90c58ac92388e9d5ed8a79fcb")
    static let dataPacket = Data(digits: "535041450101a0a1a2a307000000fc3166eb99a38926510692e6abb7b9a663725580d94fbee4dacf352d0ae0f55731c222a5668ee2ad45aa16ebbf2f49e2b12a532d8c667f2b928abf01f923a9f853957165bcd86dda819741d0aa767a25ddebf345f45ccc43f86b5b7f028acc777613627020b891101242fafe48173044f346af54113919f78232200e6cb98fc991896fbb48f3c6524023d544416e2530f4cf5cb747b812a64cddfbaf6d5e51e80684659230ba")
}

/// Builds a packet the way the comma does.
private struct Packet {
    var sequence = 0, milliseconds = 0
    var engaged = true, steering = true, leftBlinker = false, rightBlinker = false, hasLanes = true, hasPosition = true
    var speed = 20.0, latitude = 1.0, longitude = 1.0, heading = 0.0
    var path = [Double](repeating: 0, count: 8), left = [Double](repeating: 1.8, count: 6), right = [Double](repeating: -1.8, count: 6)
    var leftProbability = 0.9, rightProbability = 0.9
    var tracks: [(id: Int, kind: Int, distance: Double, left: Double, speed: Double)] = []
    var reach = 75.0
    var wayOffset: Double?
    var width = 3.6, offCentre = 0.0, lanesLeft = [0.0, 6, 6, 6, 6, 6], lanesRight = [0.0, 6, 6, 6, 6, 6], steps = 0
    var total = 0, sameWay = 0, oneWay = false, leftHand = false, driverSteers = false, brakeLights = false
    var yaw: Double? = 0

    var data: Data {
        var out: [UInt8] = Array("SPAD".utf8) + [1]
        func u16(_ value: Int) { out += [UInt8(truncatingIfNeeded: value), UInt8(truncatingIfNeeded: value >> 8)] }
        func u32(_ value: Int) { u16(value); u16(value >> 16) }
        func hundredths(_ value: Double) { u16(Int((value * 100).rounded())) }
        let flags = [(engaged, 1), (leftBlinker, 2), (rightBlinker, 4), (hasLanes, 16), (steering, 32), (wayOffset != nil, 64), (hasPosition, 128)]
        out.append(UInt8(flags.reduce(0) { $0 + ($1.0 ? $1.1 : 0) }))
        u16(sequence); u32(milliseconds); hundredths(speed)
        u32(Int((latitude * 1e7).rounded())); u32(Int((longitude * 1e7).rounded())); hundredths((heading + 360).truncatingRemainder(dividingBy: 360))
        path.forEach(hundredths)
        out += [UInt8(leftProbability * 255), UInt8(rightProbability * 255)]
        left.forEach(hundredths); right.forEach(hundredths)
        out.append(UInt8(tracks.count))
        for t in tracks { out += [UInt8(t.id), UInt8(t.kind)]; hundredths(t.distance); hundredths(t.left); hundredths(t.speed); out += [255, 0] }
        hundredths(reach); hundredths(wayOffset ?? 0)
        out += [UInt8((width * 50).rounded()), UInt8(bitPattern: Int8((offCentre * 50).rounded()))]
        out += (lanesLeft + lanesRight).map { UInt8($0 * 20) }
        out += [UInt8(truncatingIfNeeded: steps), UInt8(total), UInt8(sameWay | (oneWay ? 16 : 0) | (leftHand ? 32 : 0) | (driverSteers ? 64 : 0) | (brakeLights ? 128 : 0))]
        u16(yaw.map { Int(($0 * 100).rounded()) } ?? Int(Int16.min))
        return Data(out)
    }
    var frame: ADASFrame { ADASFrame(data)! }
}

/// A car driving at a steady speed and turn rate, with its packets and screen frames.
private final class Drive {
    let telemetry = ADASTelemetry()
    var packet = Packet()
    var time = 0.0, x = 0.0, y = 0.0
    let plane = ADASPlane(latitude: 1, longitude: 1)
    /// Changes the packet just before it is sent.
    var edit: (inout Packet, Double) -> Void = { _, _ in }
    var onFrame: (Double) -> Void = { _ in }
    var isSilent = false

    /// 20 packets and 60 frames a second.
    func run(_ seconds: Double) {
        for _ in 0..<Int((seconds * 20).rounded()) {
            time += 0.05
            let h = packet.heading * .pi / 180
            x += sin(h) * packet.speed * 0.05
            y += cos(h) * packet.speed * 0.05
            packet.heading += (packet.yaw ?? 0) * 0.05
            packet.sequence += 1
            packet.milliseconds = 1000 + Int((time * 1000).rounded())
            let place = plane.coordinate(ADASPoint(x: x, y: y))
            packet.latitude = place.latitude; packet.longitude = place.longitude
            var sent = packet
            edit(&sent, time)
            if !isSilent { telemetry.take(sent.frame, at: 100 + time) }
            for k in 0..<3 { telemetry.step(to: 100 + time + Double(k) / 60); onFrame(time + Double(k) / 60) }
        }
    }
    /// The telemetry measures from where its first packet was.
    var drawn: ADASPoint {
        let place = telemetry.plane!.coordinate(telemetry.drawn!.point)
        return plane.point(latitude: place.latitude, longitude: place.longitude)
    }
}

final class ADASPacketTests: XCTestCase {
    func testGoldenPacket() throws {
        let f = try XCTUnwrap(ADASFrame(Golden.packet))
        XCTAssertEqual(f.sequence, 258)
        XCTAssertEqual(f.stamp, 123.456, accuracy: 1e-9)
        XCTAssertEqual(f.speed, 20)
        XCTAssertEqual(f.latitude, 12.3456789, accuracy: 1e-9)
        XCTAssertEqual(f.longitude, -98.7654321, accuracy: 1e-9)
        XCTAssertEqual(f.heading, 123.45 * .pi / 180, accuracy: 1e-9)
        XCTAssertTrue(f.engaged && f.steering && f.hasLanes && f.hasPosition && f.hasWayOffset)
        XCTAssertFalse(f.leftBlinker || f.rightBlinker || f.changingLane || f.driverSteers || f.oneWay)
        XCTAssertEqual(f.path, [0, 0.02, 0.06, 0.18, 0.4, 0.8, 1.5, 2.8])
        XCTAssertEqual(f.tracks.map(\.id), [33, 61])
        XCTAssertEqual(f.tracks[0].distance, 35.5, accuracy: 1e-9)
        XCTAssertEqual(f.reach, 75)
        XCTAssertEqual(f.wayOffset, 2.5)
        XCTAssertEqual(f.evidence.width, 3.4, accuracy: 1e-9)
        XCTAssertEqual(f.mapRoad, LaneRoad(sameWay: 2, total: 4, oneWay: false))
        XCTAssertEqual(f.side, 1)
        XCTAssertFalse(f.brakeLights)
    }

    func testBrakeLightBit() {
        var packet = Packet()
        packet.total = 5; packet.sameWay = 3; packet.oneWay = true
        let dark = packet.frame
        packet.brakeLights = true
        XCTAssertTrue(packet.frame.brakeLights)
        XCTAssertFalse(dark.brakeLights || packet.frame.driverSteers)
        XCTAssertEqual(packet.frame.mapRoad, dark.mapRoad)
        XCTAssertEqual(packet.frame.oneWay, dark.oneWay)
        XCTAssertEqual(packet.data.count, 90 + 10 * packet.tracks.count, "the same size as before")
    }

#if DEBUG
    func testSimulatorLinkFrames() {
        let packet = Data((0..<180).map { UInt8($0) }), key = Data(repeating: 7, count: 70), command = Data(#"{"do":"settle"}"#.utf8)
        func message(_ kind: UInt8, _ data: Data) -> Data { Data([kind, UInt8(data.count & 255), UInt8(data.count >> 8)]) + data }
        let bytes = message(1, key) + message(1, packet) + message(9, packet) + message(1, Data(count: 300)) + message(2, command) + message(1, packet)
        let expected: [ADASLinkFrames.Message] = [.packet(key), .packet(packet), .command(command), .packet(packet)]
        for size in [1, 2, 3, 7, 100, 181, 5000] { // however the network cuts it up
            var frames = ADASLinkFrames(), out: [ADASLinkFrames.Message] = [], at = 0
            while at < bytes.count {
                let end = min(bytes.count, at + size)
                out += frames.take(bytes[at..<end])
                at = end
            }
            XCTAssertEqual(out, expected, "in pieces of \(size)")
        }
    }
#endif

    func testTimingAddsUp() throws {
        var timing = ADASTiming(at: 10)
        for i in 0..<61 {
            let start = 10 + Double(i) / 60 + (i > 30 ? 0.1 : 0)
            timing.add(.shapes, 0.001); timing.add(.sending, 0.002)
            timing.addFrame(from: start, to: start + 0.004)
            if i % 3 == 0 { timing.addPacket(behind: -500 + (i == 30 ? 0.09 : 0.01), at: start) }
        }
        timing.add(.tiles, 0.061)
        for i in 0..<30 { timing.addStep(DrivePose(x: 0, y: Double(i) * 0.5 + (i == 9 ? 0.1 : 0), h: 0), speed: 30, at: 10 + Double(i) / 60) }
        let id = timing.send(at: 10.5)
        for time in [10.52, 10.9] { timing.loaded(id, at: time) } // the second is news of the same shapes
        timing.loaded("another source", at: 10.6)
        let all = timing.summary(at: 11), parts = try XCTUnwrap(all["parts"] as? [String: [Double]])
        XCTAssertEqual(all["fps"] as? Double, 61)
        XCTAssertEqual(all["gapWorst"] as? Double ?? 0, 116.67, accuracy: 0.02)
        XCTAssertEqual(all["gapsOver50"] as? Int, 1)
        XCTAssertEqual(all["own"] as? Double ?? 0, 4, accuracy: 0.01)
        XCTAssertEqual(all["lateMiddle"] as? Double, 0)
        XCTAssertEqual(all["shapesLateWorst"] as? Double ?? 0, 20, accuracy: 0.01)
        XCTAssertEqual(all["uneven"] as? Double, 0)
        XCTAssertEqual(all["unevenWorst"] as? Double ?? 0, 10, accuracy: 0.01)
        XCTAssertEqual(all["lateWorst"] as? Double ?? 0, 80, accuracy: 0.01)
        XCTAssertEqual(parts, ["shapes": [1, 1], "sending": [2, 2], "tiles": [1, 61]])
        XCTAssertTrue(JSONSerialization.isValidJSONObject(all))
        XCTAssertTrue(JSONSerialization.isValidJSONObject(ADASTiming(at: 1).summary(at: 1)), "nothing measured")
    }

    func testWhatHappenedInALateFrame() throws {
        var timing = ADASTiming(at: 10)
        // 60 a second, with 50 ms after the 20th and 40 ms after the 40th
        var start = 10.0
        for i in 0..<60 {
            timing.addFrame(from: start, to: start + 0.001)
            if i == 20 { timing.note(.lanesCame, from: start + 0.03, to: start + 0.03) }
            if i == 30 { timing.note(.lanesCame, from: start + 0.001, to: start + 0.001) }
            if i % 10 == 0 { timing.addMapFrame(from: start + 0.002, to: start + 0.014) }
            timing.addMapFrame(from: start + 0.002, to: start + 0.004) // an ordinary one
            start += i == 20 ? 0.05 : i == 40 ? 0.04 : 1.0 / 60
        }
        let all = timing.summary(at: start), late = try XCTUnwrap(all["late"] as? [[String: Any]])
        XCTAssertEqual(late.compactMap { $0["ms"] as? Double }, [50, 40])
        XCTAssertEqual(late.compactMap { $0["with"] as? [String] }, [["lanesCame", "mapFrame"], ["mapFrame"]])
        XCTAssertEqual(late[0]["ago"] as? Double ?? 0, start - 10 - 20.0 / 60, accuracy: 0.001)
        XCTAssertEqual(all["lateWith"] as? [String: [Int]], ["lanesCame": [1, 1], "mapFrame": [2, 4]])
        XCTAssertTrue(JSONSerialization.isValidJSONObject(all))
    }

    func testBadPacketsAreRejected() {
        for length in 0..<Golden.packet.count { XCTAssertNil(ADASFrame(Golden.packet.prefix(length)), "\(length) bytes") }
        var other = Golden.packet; other[4] = 2
        XCTAssertNil(ADASFrame(other), "another version")
        other = Golden.packet; other[0] = 0
        XCTAssertNil(ADASFrame(other), "another format")
        other = Golden.packet + Data(count: 100); other[66] = 7
        XCTAssertNil(ADASFrame(other), "seven cars")
        XCTAssertEqual(ADASFrame(Golden.packet + Data(count: 40)), ADASFrame(Golden.packet), "the envelope pads short packets")
        XCTAssertNotNil(ADASFrame((Data(count: 3) + Golden.packet).dropFirst(3)), "a slice of other data")
    }

    func testLogReadsWholeEntriesOnly() {
        let one = Packet().data, entry = Data([50, 0, UInt8(one.count), 0]) + one
        let log = ADASLog(entry + entry + entry.dropLast(5))
        XCTAssertEqual(log.entries.map(\.packet), [one, one])
        XCTAssertEqual(log.entries.map(\.sent), [0.05, 0.1])
    }
}

final class ADASStreamOpenerTests: XCTestCase {
    private func opener(_ key: Data = Golden.pairingKey) -> ADASStreamOpener {
        var opener = ADASStreamOpener()
        opener.use(pairingKey: SymmetricKey(data: key))
        return opener
    }
    private func keyPacket(_ session: Data, _ key: Data, for phone: Data = Golden.pairingKey) throws -> Data {
        let head = Data("SPAE".utf8) + [1, 2] + session
        let wrap = HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: phone), salt: session, info: Data("starpilot-spad-v1/wrap".utf8), outputByteCount: 32)
        let box = try AES.GCM.seal(key, using: wrap, nonce: .init(data: Data(count: 12)), authenticating: head)
        return head + box.ciphertext + box.tag
    }
    private func dataPacket(_ session: Data, _ key: Data, _ counter: UInt8, _ plain: Data = Packet().data) throws -> Data {
        let head = Data("SPAE".utf8) + [1, 1] + session.prefix(4) + [counter, 0, 0, 0]
        let box = try AES.GCM.seal(plain + Data(count: 150 - plain.count), using: SymmetricKey(data: key), nonce: .init(data: head.suffix(8) + Data(count: 4)), authenticating: head)
        return head + box.ciphertext + box.tag
    }

    func testGoldenEnvelope() throws {
        var phone = opener()
        XCTAssertNil(phone.open(Golden.dataPacket, at: 0), "no stream key yet")
        XCTAssertNil(phone.open(Golden.keyPacket, at: 0))
        let plain = try XCTUnwrap(phone.open(Golden.dataPacket, at: 0))
        XCTAssertEqual(plain.prefix(Golden.packet.count), Golden.packet)
        XCTAssertEqual(ADASFrame(plain), ADASFrame(Golden.packet))
        XCTAssertNil(phone.open(Golden.dataPacket, at: 0), "the same packet again")
    }

    func testOnlyThePairedPhoneCanRead() {
        var stranger = opener(Data(repeating: 9, count: 32)), unpaired = ADASStreamOpener()
        XCTAssertNil(stranger.open(Golden.keyPacket, at: 0))
        XCTAssertNil(stranger.open(Golden.dataPacket, at: 0))
        XCTAssertNil(unpaired.open(Golden.keyPacket, at: 0))
        XCTAssertNil(unpaired.open(Golden.dataPacket, at: 0))
        XCTAssertFalse(stranger.needsPairing(at: 9))
        XCTAssertTrue(stranger.needsPairing(at: 11))
        stranger.use(pairingKey: SymmetricKey(data: Golden.pairingKey))
        XCTAssertFalse(stranger.needsPairing(at: 12))
        _ = stranger.open(Golden.keyPacket, at: 12)
        XCTAssertNotNil(stranger.open(Golden.dataPacket, at: 12))
    }

    func testAnyChangedByteIsRejected() {
        var phone = opener()
        _ = phone.open(Golden.keyPacket, at: 0)
        for index in Golden.dataPacket.indices {
            var changed = Golden.dataPacket; changed[index] ^= 1
            XCTAssertNil(phone.open(changed, at: 0), "data byte \(index)")
        }
        XCTAssertNotNil(phone.open(Golden.dataPacket, at: 0), "and none of those used up the counter")
        for index in Golden.keyPacket.indices {
            var changed = Golden.keyPacket, phone = opener(); changed[index] ^= 1
            _ = phone.open(changed, at: 0)
            XCTAssertNil(phone.open(Golden.dataPacket, at: 0), "key byte \(index)")
        }
    }

    func testUnencryptedPacketsAreRejected() {
        var phone = opener()
        _ = phone.open(Golden.keyPacket, at: 0)
        XCTAssertNil(phone.open(Golden.packet, at: 0))
        XCTAssertNil(phone.open(Data(), at: 0))
        XCTAssertNil(phone.open(Data("SPAE".utf8), at: 0))
    }

    func testOldPacketsAndOldSessionsStayClosed() throws {
        let a = Data(repeating: 0xa, count: 16), b = Data(repeating: 0xb, count: 16), keyA = Data(repeating: 1, count: 32), keyB = Data(repeating: 2, count: 32)
        var phone = opener()
        _ = phone.open(try keyPacket(a, keyA), at: 0)
        XCTAssertNotNil(phone.open(try dataPacket(a, keyA, 5), at: 0))
        XCTAssertNil(phone.open(try dataPacket(a, keyA, 4), at: 0), "an older counter")
        phone.use(pairingKey: nil)
        XCTAssertNil(phone.open(try dataPacket(a, keyA, 6), at: 0), "disconnected")
        phone.use(pairingKey: SymmetricKey(data: Golden.pairingKey))
        XCTAssertNil(phone.open(try dataPacket(a, keyA, 5), at: 0), "a reconnect doesn't forget the counter")
        XCTAssertNotNil(phone.open(try dataPacket(a, keyA, 7), at: 0))
        _ = phone.open(try keyPacket(b, keyB), at: 0)
        XCTAssertNotNil(phone.open(try dataPacket(b, keyB, 1), at: 0))
        _ = phone.open(try keyPacket(a, keyA), at: 0)
        XCTAssertNil(phone.open(try dataPacket(a, keyA, 9), at: 0), "a retired session")
        XCTAssertNotNil(phone.open(try dataPacket(b, keyB, 2), at: 0), "and the new one goes on")
    }
}

final class LaneChooserTests: XCTestCase {
    private typealias Evidence = ADASFrame.LaneEvidence
    /// Knows exactly how many lanes are on each side.
    private func evidence(left: Int, right: Int, steps: Int = 0, sure: Double = 4) -> Evidence {
        func scores(_ n: Int) -> [Double] { (0..<6).map { $0 == n ? 0 : -sure } }
        return Evidence(width: 3.5, right: 0, lanesLeft: scores(left), lanesRight: scores(right), steps: steps)
    }
    private let nothing = ADASFrame.LaneEvidence(width: 3.5, right: 0, lanesLeft: [0, 0, 0, 0, 0, 0], lanesRight: [0, 0, 0, 0, 0, 0], steps: 0)
    private var chooser = LaneChooser()
    private var time = 0.0
    @discardableResult private func run(_ seconds: Double, _ evidence: Evidence, mapbox: LaneRoad? = nil, comma: LaneRoad? = nil, side: Double = 1) -> LaneChooser.Choice? {
        var last: LaneChooser.Choice?
        for _ in 0..<Int((seconds / 0.05).rounded()) { time += 0.05; last = chooser.update(at: time, evidence: evidence, mapbox: mapbox, comma: comma, side: side) }
        return last
    }
    override func setUp() { chooser = LaneChooser(); time = 0 }

    func testCounts() {
        XCTAssertEqual(LaneRoad.comma(total: 4, sameWay: 0, oneWay: false), LaneRoad(sameWay: 2, total: 4, oneWay: false))
        XCTAssertEqual(LaneRoad.comma(total: 5, sameWay: 3, oneWay: false), LaneRoad(sameWay: 3, total: 5, oneWay: false))
        XCTAssertEqual(LaneRoad.comma(total: 5, sameWay: 0, oneWay: false), LaneRoad(sameWay: 2, total: 5, oneWay: false, otherSameWay: 3))
        XCTAssertEqual(LaneRoad.comma(total: 3, sameWay: 0, oneWay: true), LaneRoad(sameWay: 3, total: 3, oneWay: true))
        XCTAssertNil(LaneRoad.comma(total: 0, sameWay: 0, oneWay: false))
        XCTAssertEqual(LaneRoad.mapbox(sameWay: 2, comma: LaneRoad(sameWay: 2, total: 5, oneWay: false))?.total, 5)
        XCTAssertEqual(LaneRoad.mapbox(sameWay: 3, comma: nil)?.total, 6)
        XCTAssertNil(LaneRoad.mapbox(sameWay: 0, comma: nil))
    }

    func testOneLaneEachWay() {
        let choice = run(1, nothing, comma: LaneRoad(sameWay: 1, total: 2, oneWay: false))
        XCTAssertEqual(choice?.lane, 0)
        XCTAssertEqual(choice?.offset ?? 0, 1.75, accuracy: 1e-9)
        setUp()
        XCTAssertEqual(run(1, nothing, comma: LaneRoad(sameWay: 1, total: 2, oneWay: false), side: -1)?.offset ?? 0, -1.75, accuracy: 1e-9, "traffic on the left")
    }

    func testUnevenOneWayAndOddRoads() {
        XCTAssertEqual(run(1, evidence(left: 1, right: 1), comma: LaneRoad(sameWay: 3, total: 5, oneWay: false))?.offset ?? 0, 3.5, accuracy: 1e-9)
        setUp()
        XCTAssertEqual(run(1, evidence(left: 2, right: 0), comma: LaneRoad(sameWay: 3, total: 3, oneWay: true))?.offset ?? 0, 3.5, accuracy: 1e-9)
        for (left, right, lanes) in [(2, 0, 3), (1, 0, 2)] {
            setUp()
            let choice = run(1, evidence(left: left, right: right), comma: LaneRoad.comma(total: 5, sameWay: 0, oneWay: false))
            XCTAssertEqual(choice?.lanes, lanes, "the evidence decides who has the odd lane")
            XCTAssertEqual(choice?.lane, left)
        }
    }

    func testNoLaneBeforeTheEvidenceSupportsOne() {
        let road = LaneRoad(sameWay: 2, total: 4, oneWay: false)
        XCTAssertNil(run(10, nothing, comma: road))
        XCTAssertNil(run(0.3, evidence(left: 0, right: 1), comma: road))
        XCTAssertEqual(run(0.4, evidence(left: 0, right: 1), comma: road)?.lane, 0)
        XCTAssertEqual(run(1.3, evidence(left: 1, right: 0), comma: road)?.lane, 0, "a switch takes longer")
        XCTAssertEqual(run(0.4, evidence(left: 1, right: 0), comma: road)?.lane, 1)
    }

    func testLaneChangeAndCorner() {
        let road = LaneRoad(sameWay: 2, total: 4, oneWay: false)
        run(1, evidence(left: 0, right: 1), comma: road)
        XCTAssertEqual(run(0.05, nothing.with(steps: 1), comma: road)?.lane, 1, "a crossed line counts at once")
        XCTAssertEqual(run(0.05, nothing.with(steps: 0), comma: road)?.lane, 0)
        XCTAssertNil(run(0.05, nothing.with(steps: 64), comma: road), "a corner onto a road with the same count forgets the lane")
        XCTAssertEqual(chooser.corners, 1)
    }

    func testMapboxAndTheCommaDisagree() {
        let comma = LaneRoad(sameWay: 2, total: 4, oneWay: false), three = LaneRoad(sameWay: 3, total: 6, oneWay: false), one = LaneRoad(sameWay: 1, total: 2, oneWay: false)
        run(1, evidence(left: 1, right: 0), comma: comma)
        let before = run(1, evidence(left: 1, right: 0), mapbox: comma, comma: comma)
        XCTAssertEqual(before?.source, .mapbox)
        XCTAssertEqual(before?.lane, 1)
        run(3, evidence(left: 1, right: 0), mapbox: one, comma: comma)
        XCTAssertEqual(chooser.source, .comma, "a car beside us rules out a single lane")
        XCTAssertEqual(chooser.road, comma)
        let wide = run(4, evidence(left: 2, right: 0), mapbox: three, comma: comma)
        XCTAssertEqual(wide?.source, .mapbox)
        XCTAssertEqual(wide?.lane, 2)
    }

    func testTurnLaneAndGaps() {
        let two = LaneRoad(sameWay: 2, total: 4, oneWay: false), three = LaneRoad(sameWay: 3, total: 5, oneWay: false)
        run(1, evidence(left: 0, right: 1), mapbox: two, comma: two)
        // A turn lane appears on the left. The car is now known to have one lane on each side.
        let choice = run(3, evidence(left: 1, right: 1), mapbox: three, comma: two)
        XCTAssertEqual(choice?.lane, 1)
        XCTAssertEqual(choice?.lanes, 3)
        XCTAssertNotNil(run(2.9, evidence(left: 1, right: 1)), "a short gap in both counts")
        XCTAssertNil(run(0.3, evidence(left: 1, right: 1)), "a long one")
        setUp()
        run(1, evidence(left: 0, right: 1), mapbox: two, comma: two)
        XCTAssertEqual(run(3, evidence(left: 0, right: 1), comma: two)?.lane, 0, "Mapbox drops out and the comma takes over")
        XCTAssertEqual(chooser.source, .comma)
    }

    /// The comma scores up to five lanes to a side. Freeways are wider than that, and Mapbox draws every lane.
    func testRoadsWiderThanTheEvidence() {
        let all = evidence(left: 9, right: 9, sure: 0)
        for lanes in 1...20 {
            for road in [LaneRoad.drawn(sameWay: lanes, comma: nil), LaneRoad(sameWay: lanes, total: 2 * lanes + 1, oneWay: false, otherSameWay: lanes + 1)] {
                XCTAssertEqual(LaneChooser.scores(road, all).count, road.sameWay + (road.otherSameWay ?? 0))
            }
        }
        XCTAssertEqual(LaneChooser.scores(LaneRoad(sameWay: 3, total: 3, oneWay: true), .init(width: 3.5, right: 0, lanesLeft: [], lanesRight: [], steps: 0)).count, 3)
        for lanes in 7...9 {
            let road = LaneRoad.drawn(sameWay: lanes, comma: nil)
            for right in 0...2 { // near the outer edge, with more lanes to the left than the comma can count
                setUp()
                let open = Evidence(width: 3.5, right: 0, lanesLeft: [-6, -6, 0, 0, 0, 0], lanesRight: evidence(left: 0, right: right, sure: 6).lanesRight, steps: 0)
                let choice = run(2, open, mapbox: road)
                XCTAssertEqual(choice?.lane, lanes - 1 - right, "\(lanes) lanes, \(right) to the right")
                XCTAssertEqual(choice?.offset ?? 0, 3.5 * (Double(lanes - 1) / 2 - Double(right)), accuracy: 1e-9)
            }
            setUp()
            XCTAssertEqual(run(2, Evidence(width: 3.5, right: 0, lanesLeft: evidence(left: 1, right: 0, sure: 6).lanesLeft, lanesRight: [-6, -6, 0, 0, 0, 0], steps: 0), mapbox: road)?.lane, 1, "near the inner edge")
            // A lane change where the count to the left runs out: the comma can only guess at its last score.
            setUp()
            run(2, Evidence(width: 3.5, right: 0, lanesLeft: [-6, -6, 0, 0, 0, 0], lanesRight: evidence(left: 0, right: 0, sure: 6).lanesRight, steps: 0), mapbox: road)
            XCTAssertEqual(run(3, Evidence(width: 3.5, right: 0, lanesLeft: [0, 0, 0, 0, 0, -3], lanesRight: [-3, 0, -6, -6, -6, -6], steps: 255), mapbox: road)?.lane, lanes - 2)
        }
        setUp()
        XCTAssertNil(run(3, nothing, mapbox: LaneRoad.drawn(sameWay: 8, comma: nil))?.lane, "no lane until something supports one")
    }

    func testSideOfAOneWayRoad() {
        var side = RoadSide(), picked: Double?
        for i in 0..<400 { // 3 m right of the line, GPS 0.4 m off
            let wander = 0.3 * sin(Double(i) / 30)
            picked = side.pick(at: Double(i) * 0.05, offset: 3, distance: abs(2.6 + wander))
        }
        XCTAssertGreaterThan(picked ?? 0, 2)
    }
}

private extension ADASFrame.LaneEvidence {
    func with(steps: Int) -> Self { .init(width: width, right: right, lanesLeft: lanesLeft, lanesRight: lanesRight, steps: steps) }
}

final class ADASPoseTests: XCTestCase {
    private func filter(at speed: Double = 20) -> (PoseFilter, (inout PoseFilter, Double, ADASPoint, Double, Double, Double?) -> Void) {
        (PoseFilter(), { $0.take(at: $1, fix: $2, heading: $3, speed: $4, yaw: $5) })
    }

    func testStoppedCarHoldsStill() {
        var (f, take) = filter()
        for i in 0..<100 { take(&f, Double(i) * 0.05, ADASPoint(x: 0, y: Double(i)), 0, 20, 0) }
        take(&f, 5, ADASPoint(x: 0, y: 100), 0, 0, 0)
        let before = f.pose
        for i in 0..<400 { take(&f, 5.05 + Double(i) * 0.05, ADASPoint(x: 1.5 * sin(Double(i)), y: 100 + cos(Double(i) * 0.7)), Double(i % 6), 0, 0) }
        XCTAssertEqual(f.pose, before)
        take(&f, 25.05, ADASPoint(x: 0, y: 100), 0, 5, 0)
        XCTAssertLessThan(f.pose.point.distance(to: ADASPoint(x: 0, y: 100)), 2)
    }

    func testJumpsHaveToLast() {
        var (f, take) = filter()
        var worst = 0.0
        for i in 0..<400 {
            let t = Double(i) * 0.05, y = t * 20, isBad = (5..<5.6).contains(t)
            take(&f, t, ADASPoint(x: isBad ? 15 : 0, y: y), (8..<8.15).contains(t) ? 1.4 : 0, 20, 0)
            worst = max(worst, abs(f.x))
        }
        XCTAssertLessThan(worst, 0.1, "a jump of 0.6 s and three bad headings don't show")
        for i in 400..<800 { take(&f, Double(i) * 0.05, ADASPoint(x: 8, y: Double(i)), 0, 20, 0) }
        XCTAssertEqual(f.x, 8, accuracy: 0.6, "a lasting change does count")
    }

    func testTurnWithAndWithoutATurnRate() {
        for knows in [true, false] {
            var (f, take) = filter()
            var x = 0.0, y = 0.0, h = 0.0
            for i in 0..<300 {
                let yaw = (100..<180).contains(i) ? 0.392 : 0
                h += yaw * 0.05; x += sin(h) * 6 * 0.05; y += cos(h) * 6 * 0.05
                take(&f, Double(i) * 0.05, ADASPoint(x: x, y: y), h, 6, knows ? yaw : nil)
            }
            XCTAssertEqual(ADASMath.turn(f.h, h), 0, accuracy: 0.03, "turn rate known: \(knows)")
            XCTAssertLessThan(f.pose.point.distance(to: ADASPoint(x: x, y: y)), 1.2)
        }
    }
}

final class ADASTelemetryTests: XCTestCase {
    /// Two lanes each way, and we drive in the right one.
    private func street(_ edit: @escaping (inout Packet, Double) -> Void = { _, _ in }) -> Drive {
        let drive = Drive()
        drive.edit = { packet, time in
            packet.total = 4
            packet.sameWay = 2
            packet.wayOffset = 4
            packet.lanesLeft = [6, 0, 6, 6, 6, 6]
            packet.lanesRight = [0, 6, 6, 6, 6, 6]
            edit(&packet, time)
        }
        return drive
    }

    func testCarSitsInItsLane() {
        let drive = street()
        drive.run(8)
        XCTAssertEqual(drive.telemetry.choice?.lane, 1)
        // GPS says 4 m right of the mapped line, but the lane's middle is 5.4 m.
        XCTAssertEqual(drive.drawn.x - drive.x, 1.4, accuracy: 0.1)
        XCTAssertEqual(drive.drawn.y, drive.y + 20 * (drive.telemetry.age), accuracy: 0.05)
    }

    func testLaneChangeSlidesAndNeverJumps() {
        let drive = street { packet, time in if time > 8 { packet.steps = -1 & 255; packet.lanesLeft = [0, 6, 6, 6, 6, 6]; packet.lanesRight = [6, 0, 6, 6, 6, 6] } }
        var last: Double?, fastest = 0.0
        drive.onFrame = { time in
            guard time > 5 else { return }
            if let last { fastest = max(fastest, abs(drive.drawn.x - last) * 60) }
            last = drive.drawn.x
        }
        drive.run(14)
        XCTAssertEqual(drive.telemetry.choice?.lane, 0)
        XCTAssertLessThan(fastest, 1.7)
    }

    func testPhoneTakesOverWithoutAJump() {
        let drive = street { packet, time in if time > 6 { packet.hasPosition = false; packet.wayOffset = nil } }
        var last: ADASPoint?, biggest = 0.0
        drive.onFrame = { time in
            if time.truncatingRemainder(dividingBy: 1) < 0.02 {
                let place = drive.plane.coordinate(ADASPoint(x: drive.x + 1, y: drive.y))
                drive.telemetry.take(ADASPhoneFix(time: 100 + time, latitude: place.latitude, longitude: place.longitude, heading: 0, speed: 20, accuracy: 6))
            }
            if let last, time > 5 { biggest = max(biggest, last.distance(to: drive.drawn)) }
            last = drive.drawn
        }
        drive.run(6)
        XCTAssertEqual(drive.telemetry.positionSource, .comma)
        drive.run(8)
        XCTAssertEqual(drive.telemetry.positionSource, .phone)
        XCTAssertLessThan(biggest, 0.8, "a frame at this speed is 0.33 m")
    }

    /// The Mac plays five times as fast on the way to a picture, and moves the simulated phone once a second. That one is then 45 to 200 m behind.
    func testTheSimulatedPhoneMovesNothing() {
        let drive = street()
        drive.telemetry.usesPhone = false
        drive.packet.speed = 30
        var next = 1.0, last: ADASPoint?, biggest = 0.0
        drive.onFrame = { time in
            if time >= next {
                next += 5
                let place = drive.plane.coordinate(ADASPoint(x: drive.x, y: 30 * max(0, time - 1.5)))
                drive.telemetry.take(ADASPhoneFix(time: 100 + time, latitude: place.latitude, longitude: place.longitude, heading: nil, speed: 0, accuracy: 5))
            }
            XCTAssertNotEqual(drive.telemetry.positionSource, .phone)
            if let last, time > 4 { biggest = max(biggest, last.distance(to: drive.drawn)) }
            last = drive.drawn
        }
        drive.run(30)
        XCTAssertLessThan(biggest, 0.6, "a frame at this speed is 0.5 m")
    }

    func testPhoneAloneStillGivesAPosition() {
        let telemetry = ADASTelemetry(), plane = ADASPlane(latitude: 1, longitude: 1)
        for i in 0..<600 {
            let t = Double(i) / 60
            if i % 60 == 0 { let p = plane.coordinate(ADASPoint(x: 0, y: t * 20)); telemetry.take(ADASPhoneFix(time: t, latitude: p.latitude, longitude: p.longitude, heading: 0, speed: 20, accuracy: 5)) }
            telemetry.step(to: t)
        }
        XCTAssertEqual(telemetry.positionSource, .phone)
        XCTAssertEqual(telemetry.drawn?.y ?? 0, 600.0 / 60 * 20, accuracy: 3)
    }

    func testDropoutsHoldThenFade() {
        let drive = street()
        drive.run(5)
        XCTAssertEqual(drive.telemetry.opacity, 1)
        drive.isSilent = true
        drive.run(0.6)
        XCTAssertEqual(drive.telemetry.opacity, 1, "0.6 s doesn't show")
        drive.run(0.9)
        XCTAssertEqual(drive.telemetry.opacity, 0, "gone 1.25 s after the last packet")
        drive.isSilent = false
        drive.run(0.3)
        XCTAssertEqual(drive.telemetry.opacity, 1)
    }

    func testRestartedPluginAndLatePackets() {
        let drive = street()
        drive.run(5)
        let place = drive.drawn, late = drive.packet
        var old = late; old.sequence -= 3; old.milliseconds -= 150; old.speed = 1
        drive.telemetry.take(old.frame, at: 105.01)
        XCTAssertEqual(drive.telemetry.frame?.speed, 20, "a late packet is dropped")
        var new = late; new.sequence = 0; new.milliseconds = 10
        drive.telemetry.take(new.frame, at: 107.5)
        XCTAssertEqual(drive.telemetry.frame?.stamp ?? 0, 0.01, accuracy: 1e-9, "the comma's clock began again")
        XCTAssertLessThan(drive.telemetry.drawn!.point.distance(to: place), 5)
    }

    func testOneMarkerPerCar() {
        // The lead's id changes six times in half a second, as it did in a real merge.
        let drive = street { packet, time in packet.tracks = [(id: [12, 255, 40, 12, 255, 7][Int(time * 12) % 6], kind: 0, distance: 30, left: 0, speed: 0)] }
        drive.run(3)
        let markers = Set((0..<20).map { _ in drive.run(0.05); return drive.telemetry.smoothed!.cars.map(\.marker) }.flatMap { $0 })
        XCTAssertEqual(markers.count, 1)
    }

    func testWarnings() {
        func warning(_ distance: Double, _ closing: Double, _ speed: Double) -> Double {
            ADASTelemetry.warning(.init(distance: distance, left: 0, speed: -closing, lead: 1, marker: 0), speed: speed)
        }
        XCTAssertEqual(warning(20, 10, 25), 2)
        XCTAssertEqual(warning(40, 10, 25), 1)
        XCTAssertEqual(warning(12, 4.5, 4.5), 1, "an ordinary stop never turns red")
        XCTAssertEqual(warning(30, 0.5, 25), 0)
        XCTAssertEqual(warning(100, 5, 25), 0)
    }

    func testBrakeLights() {
        let scale = ADASOverlayGeometry.Scale(latitude: 1, zoom: 19, pitch: 70, height: 240)
        func lit(_ drive: Drive) -> Bool { ADASOverlayGeometry(drive.telemetry, scale: scale).brakeLights }
        let drive = street { packet, _ in packet.tracks = [(id: 3, kind: 0, distance: 30, left: 0, speed: 0)] }
        drive.run(2)
        XCTAssertFalse(lit(drive))
        let dark = ADASOverlayGeometry(drive.telemetry, scale: scale)
        drive.packet.brakeLights = true
        drive.run(0.05)
        XCTAssertTrue(lit(drive), "with the first packet that says so")
        let bright = ADASOverlayGeometry(drive.telemetry, scale: scale)
        XCTAssertEqual(bright.shapes.count - dark.shapes.count, 3, "a glow behind our car only")
        XCTAssertEqual(bright.cars.map(\.color), dark.cars.map(\.color), "other cars look the same")
        drive.isSilent = true
        drive.run(0.3)
        XCTAssertTrue(lit(drive), "a few lost packets don't make them flicker")
        drive.run(0.3)
        XCTAssertGreaterThan(drive.telemetry.opacity, 0.5)
        XCTAssertFalse(lit(drive), "dark when the data is old, before the overlay fades")
        drive.isSilent = false
        drive.run(0.05)
        XCTAssertTrue(lit(drive))
        drive.packet.brakeLights = false
        drive.run(0.05)
        XCTAssertFalse(lit(drive))
        let place = DrivePose(x: 0, y: 0, h: 0), white = ADASOverlayGeometry.white
        XCTAssertEqual(ADASCarBody.layers(at: place, color: white, brakes: true).count, ADASCarBody.layers(at: place, color: white).count + 1)
    }

    func testOverlayShapes() {
        let scale = ADASOverlayGeometry.Scale(latitude: 1, zoom: 19, pitch: 70, height: 240)
        let drive = street { packet, _ in packet.tracks = [(id: 3, kind: 0, distance: 30, left: 0, speed: 0)] }
        drive.run(4)
        var g = ADASOverlayGeometry(drive.telemetry, scale: scale)
        XCTAssertEqual(Set(g.shapes.map(\.kind)), [.path, .pathEdge, .lane, .shade, .halo])
        XCTAssertEqual(g.cars.count, 1)
        XCTAssertEqual(g.cars[0].distance ?? 0, 30, accuracy: 0.2)
        // 30 m from our bumper, which is 1.52 m ahead of the comma, and half a car further to its middle.
        XCTAssertEqual(g.cars[0].place.y - drive.telemetry.drawn!.y, 33.92, accuracy: 0.2)
        let steering = g.shapes.first { $0.kind == .path }!.color!
        drive.packet.driverSteers = true
        drive.run(2)
        let byHand = ADASOverlayGeometry(drive.telemetry, scale: scale).shapes.first { $0.kind == .path }!.color!
        XCTAssertGreaterThan(byHand.red, steering.red, "the path turns pale while the driver steers")
        drive.packet.speed = 0
        drive.packet.reach = 0.5
        drive.run(3)
        g = ADASOverlayGeometry(drive.telemetry, scale: scale)
        XCTAssertFalse(g.shapes.contains { $0.kind == .path }, "stopped, no path runs through the car ahead")
        XCTAssertEqual(ADASCarBody.layers(at: DrivePose(x: 0, y: 0, h: 0), color: ADASOverlayGeometry.white).map(\.top).max(), 1.43)
    }
}

/// Nothing may look ahead: a drive that is cut short gives exactly the same picture up to there, whatever would have come later.
final class ADASCausalTests: XCTestCase {
    private func picture(until end: Double, spoil: Double = .infinity) -> [String] {
        let drive = Drive()
        var out: [String] = [], painter = ADASRoadPainter()
        drive.edit = { packet, time in
            packet.total = 4; packet.sameWay = 2; packet.wayOffset = 4 + 0.3 * sin(time)
            packet.lanesLeft = [6, 0, 6, 6, 6, 6]; packet.lanesRight = [0, 6, 6, 6, 6, 6]
            packet.path = (0..<8).map { Double($0) * 0.1 * sin(time / 2) }
            packet.tracks = [(id: 3, kind: 0, distance: 30 + sin(time) * 4, left: 0.2, speed: cos(time) * 4), (id: 9, kind: 2, distance: 12, left: -3.4, speed: 1)]
            if time > spoil { packet.path = packet.path.map { $0 + 5 }; packet.speed = 3; packet.tracks = []; packet.steps = 64 }
        }
        drive.onFrame = { time in
            guard time <= end else { return }
            let t = drive.telemetry, g = ADASOverlayGeometry(t, scale: .init(latitude: 1, zoom: 19, pitch: 70, height: 240))
            let road = painter.paint(ADASRoadSurface(t), at: t.pose?.point ?? ADASPoint(x: 0, y: 0), dt: 1 / 60)
            out.append("\(String(describing: t.drawn)) \(String(describing: t.choice)) \(t.opacity) \(t.filter) \(g.shapes.last?.ring ?? []) \(g.cars) \(road?.count ?? -1) \(road?.last?.ring ?? [])")
        }
        drive.run(min(spoil, end) + 2)
        return out
    }

    func testCutShort() {
        let whole = picture(until: 16)
        for end in [0.5, 2.05, 3.3, 5, 7.75, 9.1, 12, 15.2] {
            let part = picture(until: end, spoil: end)
            XCTAssertGreaterThan(part.count, Int(end * 59) - 2)
            XCTAssertEqual(part, Array(whole.prefix(part.count)), "cut at \(end) s")
        }
    }
}

final class ADASRoadTests: XCTestCase {
    private let plane = ADASPlane(latitude: 1, longitude: 1)
    private func place(_ x: Double, _ y: Double) -> (latitude: Double, longitude: Double) { plane.coordinate(ADASPoint(x: x, y: y)) }
    private func stop(_ x: Double, _ y: Double, lanes: Int, junction: Bool = true) -> ADASRoadLine.Stop { let p = place(x, y); return .init(latitude: p.latitude, longitude: p.longitude, lanes: lanes, isJunction: junction) }
    private func line() -> ADASRoadLine { // north for 300 m, then right
        ADASRoadLine(id: 1, coordinates: [place(0, 0), place(0, 150), place(0, 300), place(100, 300)], stops: [stop(0, 0, lanes: 0), stop(0, 150, lanes: 3), stop(0, 300, lanes: 2)], plane: plane)!
    }

    func testSnapAndLanes() throws {
        let line = line()
        let on = try XCTUnwrap(line.snap(DrivePose(x: 4, y: 100, h: 0)))
        XCTAssertEqual(on.along, 100, accuracy: 0.01)
        XCTAssertEqual(on.right, 4, accuracy: 0.01)
        XCTAssertNil(line.snap(DrivePose(x: 4, y: 100, h: .pi)), "against its direction")
        XCTAssertNil(line.snap(DrivePose(x: 25, y: 100, h: 0)), "too far")
        func lanes(_ y: Double) -> Int { line.lanes(at: .init(along: y, right: 0)) }
        XCTAssertEqual([lanes(40), lanes(60), lanes(149), lanes(160), lanes(210)], [0, 3, 3, 0, 2], "a count holds for the last 100 m before its intersection")
        let trail = (0...20).map { ADASPoint(x: 2, y: Double($0) * 2 - 40) }, painted = line.painted(behind: trail)
        XCTAssertEqual(painted.first?.y ?? 0, -40, accuracy: 0.01, "straight back, as far as the car came that way")
        XCTAssertEqual(painted.last?.y ?? 0, 300, accuracy: 0.01)
        XCTAssertEqual(painted.last?.x ?? 9, 0, accuracy: 0.01, "stops at the corner")
        XCTAssertEqual(line.painted(behind: (0...20).map { ADASPoint(x: Double($0) * 2 - 40, y: 0) }).first?.y ?? 9, 0, accuracy: 0.01, "the car came round a corner, so nothing is behind the line")
    }

    func testPartOfALongRoute() throws {
        let route = (0...100).map { place(0, Double($0) * 50) }
        let part = try XCTUnwrap(ADASRoadLine.part(of: route, stops: [(index: 42, lanes: 2, isJunction: true), (index: 90, lanes: 4, isJunction: true)], id: 5,
                                                   near: DrivePose(x: 2, y: 2020, h: 0), ahead: 300, plane: plane))
        XCTAssertLessThan(part.points[0].y, 1991)
        XCTAssertGreaterThan(part.points[0].y, 1900)
        XCTAssertGreaterThan(part.points.last!.y, 2300)
        XCTAssertLessThan(part.points.last!.y, 2420)
        XCTAssertEqual(part.lanes(at: part.snap(DrivePose(x: 2, y: 2050, h: 0))!), 2)
        XCTAssertEqual(part.junctions.count, 1)
        XCTAssertNil(ADASRoadLine.part(of: route, stops: [], id: 5, near: DrivePose(x: 60, y: 2020, h: 0), ahead: 300, plane: plane))
    }

    func testRoadGraph() throws {
        func piece(_ id: UInt, _ from: Double, _ to: Double, lanes: Int, forks: Bool) -> ADASGraphRoad.Piece {
            .init(id: id, coordinates: [from, (from + to) / 2, to].map { let p = place(0, $0); return .init(latitude: p.latitude, longitude: p.longitude) }, lanes: lanes, forks: forks)
        }
        let road = try XCTUnwrap(ADASGraphRoad(id: 2, pieces: [piece(1, 0, 60, lanes: 2, forks: true), piece(2, 60, 200, lanes: 0, forks: false), piece(3, 200, 400, lanes: 3, forks: false)], plane: plane))
        XCTAssertEqual([30, 100, 300].map { road.lanes(at: .init(along: $0, right: 0)) }, [2, 0, 3])
        XCTAssertEqual(road.line.junctions.count, 1)
        XCTAssertEqual(road.line.length, 400, accuracy: 0.1)
        XCTAssertNil(ADASGraphRoad(id: 2, pieces: [], plane: plane))
    }

    func testDirectionsAnswer() throws {
        func pair(_ x: Double, _ y: Double) -> [Double] { let p = place(x, y); return [p.longitude, p.latitude] }
        let answer: [String: Any] = ["routes": [["distance": 200.0, "geometry": ["coordinates": [pair(0, 0), pair(0, 100), pair(0, 200)]],
            "legs": [["steps": [["intersections": [["location": pair(0, 0), "bearings": [0]], ["location": pair(0, 100), "bearings": [0, 90, 180], "lanes": [["valid": true], ["valid": false]]]]]]]]]]]
        let (line, length) = try XCTUnwrap(ADASRoadLine.directions(JSONSerialization.data(withJSONObject: answer), id: 3, plane: plane))
        XCTAssertEqual(length, 200)
        XCTAssertEqual(line.lanes(at: .init(along: 90, right: 0)), 2)
        XCTAssertNil(ADASRoadLine.directions(Data("{}".utf8), id: 3, plane: plane))
        let question = RoadAheadPolicy.Question(pose: DrivePose(x: 3, y: 5, h: 0), time: 0, distance: 250)
        XCTAssertTrue(RoadAheadPolicy.isUsable(line, length: 200, question: question))
        XCTAssertFalse(RoadAheadPolicy.isUsable(line, length: 500, question: question), "around the block")
    }

    func testRequestsStayRare() {
        var policy = RoadAheadPolicy(), asked = 0
        for i in 0..<3600 { // an hour at 20 m/s, always answered with a 400 m line
            let t = Double(i), y = t * 20, start = policy.asked?.pose.y ?? 0
            if policy.question(at: t, pose: DrivePose(x: 0, y: y, h: 0), speed: 20, onLine: i > 0, left: start + 400 - y) != nil { asked += 1; policy.answered() }
        }
        XCTAssertLessThan(asked, 285)
        XCTAssertGreaterThan(asked, 200)
        policy.restart()
        XCTAssertNotNil(policy.question(at: 4000, pose: DrivePose(x: 0, y: 0, h: 0), speed: 0, onLine: false, left: 0))
        XCTAssertNil(policy.question(at: 4005, pose: DrivePose(x: 0, y: 100, h: 0), speed: 0, onLine: false, left: 0), "one at a time")
        XCTAssertNotNil(policy.question(at: 4011, pose: DrivePose(x: 0, y: 100, h: 0), speed: 0, onLine: false, left: 0), "no answer came")
    }

    func testBudgetEndsAndComesBack() throws {
        let name = "adas.tests.\(UUID().uuidString)", store = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { store.removePersistentDomain(forName: name) }
        let start = DateComponents(calendar: Calendar(identifier: .gregorian), year: 2030, month: 5, day: 30).date!
        var budget = RequestBudget(store: store, name: "x", perHour: 3, perMonth: 5)
        XCTAssertEqual((0..<5).map { budget.spend(at: start.addingTimeInterval(Double($0))) }, [true, true, true, false, false])
        XCTAssertEqual((0..<3).map { budget.spend(at: start.addingTimeInterval(4000 + Double($0))) }, [true, true, false])
        var later = RequestBudget(store: store, name: "x", perHour: 3, perMonth: 5)
        XCTAssertFalse(later.spend(at: start.addingTimeInterval(9000)), "a restart of the app doesn't reset the month")
        XCTAssertTrue(later.spend(at: start.addingTimeInterval(5 * 86400)), "the next month does")
    }

    func testPaintedRoadHoldsTheCar() throws {
        for oneWay in [false, true] {
            let drive = Drive()
            drive.edit = { packet, _ in
                packet.total = oneWay ? 2 : 4; packet.sameWay = 2; packet.oneWay = oneWay; packet.wayOffset = oneWay ? 1.8 : 5.4
                packet.lanesLeft = [6, 0, 6, 6, 6, 6]; packet.lanesRight = [0, 6, 6, 6, 6, 6]
            }
            drive.run(8)
            let road = try XCTUnwrap(ADASRoadSurface(drive.telemetry))
            XCTAssertEqual(road.sides.left + road.sides.right, 2 * ((oneWay ? 3.6 : 7.2) + 0.6), accuracy: 0.01)
            XCTAssertEqual(road.cuts.count, oneWay ? 1 : 3)
            XCTAssertEqual(road.cuts.filter(\.isSolid).count, oneWay ? 0 : 1, "solid only between the two directions")
            var painter = ADASRoadPainter()
            let shapes = try XCTUnwrap(painter.paint(road, at: drive.drawn, dt: 1 / 60))
            XCTAssertNil(painter.paint(road, at: drive.drawn, dt: 0), "unchanged, so not sent again")
            let ring = shapes.first { $0.kind == .road }!.ring, near = ring.filter { abs($0.y - drive.drawn.y) < 3 }.map(\.x)
            XCTAssertGreaterThan(near.max()!, drive.drawn.x + 1.8)
            XCTAssertLessThan(near.min()!, drive.drawn.x - 1.8)
            XCTAssertEqual(painter.paint(nil, at: drive.drawn, dt: 0), [])
        }
        // No lane count at all: still wide enough for the car's own lane.
        let drive = Drive()
        drive.packet.wayOffset = 3
        drive.run(4)
        let road = try XCTUnwrap(ADASRoadSurface(drive.telemetry))
        XCTAssertEqual(road.sides.right, 3 + 1.8 + 0.6, accuracy: 0.3)
        XCTAssertEqual(road.sides.left, 2.4 + 0.6, accuracy: 0.01, "and no wider on the side where nothing is known")
    }

    /// The paint has its lane lines where openpilot sees them, also when the map has the car half a lane off.
    func testPaintedLinesAgreeWithTheLanesSeen() throws {
        let points = (0...40).map { place(-4, Double($0) * 25 - 50) }, line = ADASRoadLine(id: 7, coordinates: points, stops: [], plane: plane)!, drive = Drive()
        for off in stride(from: -1.5, through: 1.5, by: 0.5) {
            let roads = OneRoad(ADASRoadLine(id: 7, coordinates: points.map { (latitude: $0.latitude, longitude: $0.longitude + off * 1e-5) }, stops: [], plane: plane) ?? line)
            drive.telemetry.roads = roads
            drive.edit = { packet, _ in packet.lanesLeft = [6, 0, 6, 6, 6, 6]; packet.lanesRight = [0, 6, 6, 6, 6, 6] }
            drive.run(3)
            let t = drive.telemetry, road = try XCTUnwrap(ADASRoadSurface(t)), right = try XCTUnwrap(t.roadLine?.snap(t.pose!)).right + (t.shift ?? 0) - (t.frame?.evidence.right ?? 0)
            let width = try XCTUnwrap(t.frame?.evidence.width), nearest = road.cuts.map { abs($0.offset - (right - width / 2)) }.min() ?? 9
            XCTAssertLessThan(nearest, 0.05, "a dash on our lane's left line")
        }
    }

    private final class OneRoad: RoadLineSource {
        let line: ADASRoadLine
        init(_ line: ADASRoadLine) { self.line = line }
        func road(at now: Double, pose: DrivePose, speed: Double, plane: ADASPlane) -> (line: ADASRoadLine, lanes: Int)? { (line, 2) }
        func restart() {}
    }

    /// Cars that wait or drive in the next lanes stand on road, even where the map knows of only one lane. Cross traffic adds none.
    func testLanesThatOthersUseArePainted() throws {
        let drive = Drive()
        var painter = ADASRoadPainter()
        drive.edit = { packet, _ in
            packet.total = 1; packet.sameWay = 1; packet.oneWay = true; packet.wayOffset = 0
            packet.tracks = [(id: 5, kind: 2, distance: 12, left: -3.4, speed: 0), (id: 6, kind: 2, distance: 20, left: 7, speed: 0)]
        }
        drive.onFrame = { [unowned drive] _ in _ = painter.paint(ADASRoadSurface(drive.telemetry), at: drive.drawn, dt: 1 / 60) }
        drive.run(6)
        let p = try XCTUnwrap(drive.telemetry.drawn)
        XCTAssertEqual(drive.telemetry.lanesBeside.left, 2)
        XCTAssertEqual(drive.telemetry.lanesBeside.right, 1)
        for (ahead, left) in [(0.0, 0.0), (30, 0), (16, -3.4), (24, 7)] { XCTAssertTrue(painter.covers(p.place(ahead: ahead, left: left)), "\(ahead) m ahead, \(left) m to the left") }
        XCTAssertFalse(painter.covers(p.place(ahead: 16, left: -9)))

        let crossing = Drive()
        crossing.edit = { packet, time in
            packet.speed = 0
            packet.tracks = [(id: 5, kind: 2, distance: 20, left: 15 - time.truncatingRemainder(dividingBy: 3) * 10, speed: 0)]
        }
        crossing.packet.speed = 0
        crossing.run(9)
        XCTAssertEqual(crossing.telemetry.lanesBeside.left + crossing.telemetry.lanesBeside.right, 0)
    }

    /// In a tight bend the paint stays one plain shape: it never folds over itself, and nothing in it is see-through on a mapped road.
    func testThePaintHoldsTogetherInABend() throws {
        let bend = (0...30).map { i -> (latitude: Double, longitude: Double) in let a = Double(i) / 30 * .pi / 2; return place(12 - 12 * cos(a), 12 * sin(a)) } + (1...10).map { place(12 + Double($0) * 20, 12) }
        let drive = Drive(), roads = OneRoad(ADASRoadLine(id: 3, coordinates: bend, stops: [], plane: plane)!)
        drive.telemetry.roads = roads
        drive.packet.speed = 2
        drive.run(1)
        XCTAssertEqual(ADASRoadSurface(drive.telemetry)?.lineID, 3)
        var painter = ADASRoadPainter()
        let shapes = painter.paint(ADASRoadSurface(drive.telemetry), at: drive.drawn, dt: 1 / 60) ?? []
        XCTAssertFalse(shapes.isEmpty)
        XCTAssertTrue(shapes.allSatisfy { $0.opacity == 1 })
        for shape in shapes where shape.kind == .road {
            func turn(_ a: ADASPoint, _ b: ADASPoint, _ c: ADASPoint) -> Double { (b.x - a.x) * (c.y - a.y) - (b.y - a.y) * (c.x - a.x) }
            let ring = shape.ring, n = ring.count
            for i in 0..<n { for j in (i + 2)..<max(i + 2, n) where (j + 1) % n != i {
                let (a, b, c, d) = (ring[i], ring[(i + 1) % n], ring[j], ring[(j + 1) % n])
                XCTAssertFalse(turn(a, b, c) * turn(a, b, d) < -1e-6 && turn(c, d, a) * turn(c, d, b) < -1e-6, "edges \(i) and \(j) cross")
            } }
        }
    }

    func testParkedCarsWidenTheRoad() throws {
        let drive = Drive()
        drive.edit = { packet, time in
            packet.speed = 8; packet.total = 2; packet.sameWay = 1; packet.wayOffset = 1.8
            packet.tracks = [(id: 5, kind: 2, distance: 20 - time.truncatingRemainder(dividingBy: 2) * 8, left: -3.4, speed: -8), (id: 6, kind: 2, distance: 34 - time.truncatingRemainder(dividingBy: 2) * 8, left: -3.4, speed: -8)]
        }
        drive.packet.speed = 8
        drive.run(5)
        let road = try XCTUnwrap(ADASRoadSurface(drive.telemetry))
        XCTAssertGreaterThan(road.parking, 1)
        XCTAssertLessThanOrEqual(road.parking, 3.7)
    }

    func testOverlayFollowsTheRoadLine() throws {
        final class Roads: RoadLineSource {
            let line: ADASRoadLine
            init(_ line: ADASRoadLine) { self.line = line }
            func road(at now: Double, pose: DrivePose, speed: Double, plane: ADASPlane) -> (line: ADASRoadLine, lanes: Int)? { (line, 2) }
            func restart() {}
        }
        // Mapbox's line, with GPS 4 m to its right. In a two-lane direction the car belongs 1.8 or 5.4 m from it.
        let points = (0...40).map { place(-4, Double($0) * 25 - 50) }
        let roads = Roads(ADASRoadLine(id: 7, coordinates: points, stops: [], plane: plane)!), drive = Drive()
        drive.telemetry.roads = roads
        drive.edit = { packet, _ in packet.lanesLeft = [6, 0, 6, 6, 6, 6]; packet.lanesRight = [0, 6, 6, 6, 6, 6] }
        drive.run(10)
        XCTAssertEqual(drive.telemetry.choice?.source, .mapbox)
        XCTAssertEqual(drive.drawn.x, -4 + 5.4, accuracy: 0.1)
        XCTAssertEqual(ADASRoadSurface(drive.telemetry)?.lineID, 7)
        drive.telemetry.tuning.countSource = .commaOnly
        drive.run(6)
        XCTAssertNil(drive.telemetry.roadLine)
    }
}

/// Mapbox's lane detail, on made-up roads cut into tiles the way Mapbox cuts them.
final class ADASLaneDetailTests: XCTestCase {
    // MARK: Lanes

    private struct Paint { var at: Double; var kind = "lanes"; var type = "dashed"; var color = "white" }
    /// A road that runs north with lines at these offsets, and the car at 0.
    private func cut(_ lines: [Paint], off: [ClosedRange<Double>] = [], surface: ClosedRange<Double>? = nil, side: Double = 1, allowed: [Int]? = nil, extra: [LaneDetail.Feature] = []) -> LaneCut? {
        let detail = LaneDetail()
        func box(_ x: ClosedRange<Double>, _ kind: String) -> LaneDetail.Feature {
            let ring = [(x.lowerBound, -50.0), (x.upperBound, -50), (x.upperBound, 50), (x.lowerBound, 50), (x.lowerBound, -50)].map { ADASPoint(x: $0.0, y: $0.1) }
            return .init(layer: "hd_road_polygon", properties: ["class": kind], shape: .polygons([[ring]]))
        }
        let road = surface ?? (lines.map(\.at).min() ?? -5)...(lines.map(\.at).max() ?? 5)
        let features = [box(road, "road")] + off.map { box($0, "road_island") } + lines.map {
            LaneDetail.Feature(layer: "hd_road_line", properties: ["class": $0.kind, "line_type": $0.type, "color": $0.color],
                               shape: .lines([[ADASPoint(x: $0.at, y: -50), ADASPoint(x: $0.at, y: 50)]]))
        } + extra
        detail.add(tile: "a", bounds: .init(minX: -100, minY: -100, maxX: 100, maxY: 100), features: features)
        let pose = DrivePose(x: 0, y: 0, h: 0)
        detail.follow(pose)
        return detail.cut(at: pose, side: side, drawn: 0, allowed: allowed)
    }
    private let edge = "edge"
    private func check(_ cut: LaneCut?, _ centres: [Double], _ message: String, line: UInt = #line) {
        XCTAssertEqual(cut?.count ?? 0, centres.count, message, line: line)
        for (a, b) in zip(cut?.centres ?? [], centres) { XCTAssertEqual(a, b, accuracy: 0.06, message, line: line) }
    }

    func testOurSideOfTheRoad() {
        let twoWay = [Paint(at: -9, kind: "edge", type: "solid"), Paint(at: -5.5), Paint(at: -2.1, type: "solid", color: "yellow"), Paint(at: -1.9, type: "solid", color: "yellow"), Paint(at: 1.7), Paint(at: 5.2, kind: "edge", type: "solid")]
        check(cut(twoWay), [-0.1, 3.45], "double yellow is one line, and ours is right of it")
        XCTAssertEqual(cut(twoWay)?.total, 4)
        let mirrored = twoWay.map { Paint(at: -$0.at, kind: $0.kind, type: $0.type, color: $0.color) }
        check(cut(mirrored, side: -1), [-3.45, 0.1], "traffic on the left")
        check(cut([Paint(at: -5.2, kind: "edge", type: "solid"), Paint(at: -1.7), Paint(at: 1.8), Paint(at: 5.3, kind: "edge", type: "solid")]), [-3.45, 0.05, 3.55], "one-way")
        let median = [Paint(at: -12, kind: "edge"), Paint(at: -8.5), Paint(at: -5, kind: "road_island"), Paint(at: -2, kind: "road_island"), Paint(at: 1.6), Paint(at: 5.2, kind: "edge")]
        check(cut(median, off: [-5 ... -2]), [-0.2, 3.4], "a median splits the road")
    }

    func testShouldersTurnLanesParkingAndBikes() {
        let ramp = [Paint(at: -5.2, kind: "edge"), Paint(at: -1.7), Paint(at: 1.8, type: "solid"), Paint(at: 4.4, kind: "edge")]
        check(cut(ramp, allowed: [2]), [-3.45, 0.05], "the comma's map says two, so the gap is a shoulder")
        check(cut(ramp, allowed: [3]), [-3.45, 0.05, 3.1], "it says three, so it's a turn lane")
        check(cut(ramp), [-3.45, 0.05], "with no count, 2.6 m is a shoulder")
        let turn = [Paint(at: -5.2, kind: "edge"), Paint(at: -1.7), Paint(at: 1.8, type: "solid"), Paint(at: 5.3, kind: "edge")]
        check(cut(turn), [-3.45, 0.05, 3.55], "and 3.5 m a turn lane")
        let parking = [Paint(at: -2, type: "solid", color: "yellow"), Paint(at: 3.9, kind: "edge")]
        check(cut(parking), [-0.25], "a wide lane is measured from its inner line")
        let bike = [Paint(at: -1.8, type: "solid", color: "yellow"), Paint(at: 1.7, type: "solid"), Paint(at: 3.2, kind: "edge")]
        check(cut(bike), [-0.05], "1.5 m is too narrow for a car")
    }

    func testNoLinesAndOtherRoads() {
        XCTAssertNil(cut([], surface: -10...10), "a junction has no lines")
        let across = LaneDetail.Feature(layer: "hd_road_line", properties: ["class": "edge", "line_type": "solid"], shape: .lines([[ADASPoint(x: -40, y: 1), ADASPoint(x: 40, y: 2)]]))
        check(cut([Paint(at: -1.7, kind: "edge"), Paint(at: 1.8, kind: "edge")], extra: [across]), [0.05], "a line that crosses isn't ours")
        // A bridge overhead with its own lines
        let high: [String: Any] = ["class": "edge", "line_type": "solid", "3d_elevation_id": "up"]
        let bridge = [LaneDetail.Feature(layer: "hd_road_line", properties: high, shape: .lines([[ADASPoint(x: 0.4, y: -50), ADASPoint(x: 0.4, y: 50)]])),
                      LaneDetail.Feature(layer: "hd_road_elevation", properties: ["3d_elevation_id": "up", "version": "1.0.1", "type": "curve_meta", "fixed_height": 80_000.0], shape: .polygons([]))]
        check(cut([Paint(at: -1.7, kind: "edge"), Paint(at: 1.8, kind: "edge")], extra: bridge), [0.05], "lines at another height don't count")
    }

    /// GPS that points 1.5 degrees off. The camera's lines and the map's show it, and the car, its path and the lead turn onto the lane.
    func testTheLinesCorrectTheBearing() throws {
        for wrong in [1.5, -1.5, 0] {
            let drive = Drive(), detail = LaneDetail()
            drive.packet.speed = 12; drive.packet.oneWay = true; drive.packet.total = 3; drive.packet.sameWay = 3; drive.packet.width = 3.5
            drive.packet.left = [Double](repeating: 1.75, count: 6); drive.packet.right = [Double](repeating: -1.75, count: 6)
            drive.packet.lanesLeft = [6, 0, 6, 6, 6, 6]; drive.packet.lanesRight = [6, 0, 6, 6, 6, 6]
            drive.edit = { sent, time in
                sent.heading += wrong
                if time > 14 { sent.leftProbability = 0.1; sent.rightProbability = 0.1 } // a junction
            }
            drive.telemetry.laneDetail = detail
            drive.run(0.1)
            func line(_ x: Double, _ kind: String, _ type: String) -> LaneDetail.Feature { .init(layer: "hd_road_line", properties: ["class": kind, "line_type": type, "color": "white"], shape: .lines([[ADASPoint(x: x, y: -50), ADASPoint(x: x, y: 500)]])) }
            let ring = [(-5.25, -50.0), (5.25, -50), (5.25, 500), (-5.25, 500), (-5.25, -50)].map { ADASPoint(x: $0.0, y: $0.1) }
            detail.add(tile: "a", bounds: .init(minX: -500, minY: -500, maxX: 500, maxY: 500), features: [
                .init(layer: "hd_road_polygon", properties: ["class": "road"], shape: .polygons([[ring]])),
                line(-5.25, "edge", "solid"), line(-1.75, "lanes", "dashed"), line(1.75, "lanes", "dashed"), line(5.25, "edge", "solid"),
            ])
            drive.run(13)
            XCTAssertEqual(drive.telemetry.choice?.lane, 1)
            XCTAssertEqual(drive.telemetry.laneTurn * 180 / .pi, -wrong, accuracy: 0.15)
            XCTAssertEqual(sin(try XCTUnwrap(drive.telemetry.drawn).h) * 180 / .pi, 0, accuracy: 0.15, "along the lane")
            drive.run(3)
            XCTAssertEqual(sin(try XCTUnwrap(drive.telemetry.drawn).h) * 180 / .pi, 0, accuracy: 0.2, "held across a junction")
            drive.run(12)
            XCTAssertEqual(drive.telemetry.laneTurn, 0, accuracy: 0.004, "and let go")
        }
    }

    /// Eight lanes one way, as on a wide freeway, with GPS 1.2 m off. The comma's packet has room for six.
    func testAWideFreeway() throws {
        for (lane, left, right) in [(7, [6.0, 6, 0, 0, 0, 0], [0.0, 6, 6, 6, 6, 6]), (6, [6, 6, 0, 0, 0, 0], [6, 0, 6, 6, 6, 6]), (0, [0, 6, 6, 6, 6, 6], [6, 6, 0, 0, 0, 0]), (1, [6, 0, 6, 6, 6, 6], [6, 6, 0, 0, 0, 0])] {
            for hasCount in [true, false] {
                let drive = Drive(), detail = LaneDetail(), start = 3.5 * (Double(lane) - 3.5) + 1.2
                drive.x = start
                drive.packet.speed = 25; drive.packet.width = 3.5; drive.packet.oneWay = true
                if hasCount { drive.packet.total = 8; drive.packet.sameWay = 8 }
                drive.packet.left = [Double](repeating: 1.75, count: 6); drive.packet.right = [Double](repeating: -1.75, count: 6)
                drive.packet.lanesLeft = left; drive.packet.lanesRight = right
                drive.telemetry.laneDetail = detail
                drive.run(0.1)
                func line(_ x: Double, _ kind: String, _ type: String) -> LaneDetail.Feature { .init(layer: "hd_road_line", properties: ["class": kind, "line_type": type, "color": "white"], shape: .lines([[ADASPoint(x: x - start, y: -50), ADASPoint(x: x - start, y: 900)]])) }
                let ring = [(-14.0, -50.0), (14, -50), (14, 900), (-14, 900), (-14, -50)].map { ADASPoint(x: $0.0 - start, y: $0.1) }
                var features: [LaneDetail.Feature] = [.init(layer: "hd_road_polygon", properties: ["class": "road"], shape: .polygons([[ring]]))]
                for i in 0...8 { features.append(i % 8 == 0 ? line(3.5 * Double(i) - 14, "edge", "solid") : line(3.5 * Double(i) - 14, "lanes", "dashed")) }
                detail.add(tile: "a", bounds: .init(minX: -900, minY: -900, maxX: 900, maxY: 900), features: features)
                drive.run(8)
                XCTAssertEqual(drive.telemetry.cut?.count, 8)
                XCTAssertEqual(drive.telemetry.choice?.lane, lane)
                XCTAssertEqual(drive.drawn.x, 3.5 * (Double(lane) - 3.5), accuracy: 0.1, "in the middle of its lane")
                XCTAssertNotNil(ADASRoadSurface(drive.telemetry))
            }
        }
    }

    /// A straight road north, painted at these places: metres to the right of where the car starts.
    private func road(_ paint: [(at: Double, kind: String, color: String)], from: Double = -50, to: Double = 900) -> [LaneDetail.Feature] {
        let left = paint[0].at - 0.3, right = paint[paint.count - 1].at + 0.3
        let ring = [(left, from), (right, from), (right, to), (left, to), (left, from)].map { ADASPoint(x: $0.0, y: $0.1) }
        return [.init(layer: "hd_road_polygon", properties: ["class": "road"], shape: .polygons([[ring]]))] + paint.map {
            .init(layer: "hd_road_line", properties: ["class": $0.kind, "line_type": $0.kind == "edge" ? "solid" : "dashed", "color": $0.color], shape: .lines([[ADASPoint(x: $0.at, y: from), ADASPoint(x: $0.at, y: to)]]))
        }
    }
    private let everywhere = LaneDetail.Box(minX: -900, minY: -900, maxX: 900, maxY: 900)

    /// Seven lanes one way, and all that the comma sees is one lane to the left and none to the right. No lane fits that, so the lane isn't known. The car still belongs in the middle of one, wherever GPS has it.
    func testAFreewayWiderThanTheCommaCanSee() throws {
        for off in [-1.7, -1.2, -0.5, 0, 0.6, 1.3, 1.7] { // the car is really in the middle of the fourth lane, and GPS is off by this
            let drive = Drive(), detail = LaneDetail()
            drive.packet.speed = 25; drive.packet.width = 3.5; drive.packet.oneWay = true
            drive.packet.left = [Double](repeating: 1.75, count: 6); drive.packet.right = [Double](repeating: -1.75, count: 6)
            drive.packet.lanesLeft = [6, 0, 6, 6, 6, 6]; drive.packet.lanesRight = [0, 6, 6, 6, 6, 6]
            drive.telemetry.laneDetail = detail
            drive.run(0.1)
            detail.add(tile: "a", bounds: everywhere, features: road((0...7).map { (3.5 * Double($0) - 12.25 - off, $0 == 7 ? "edge" : "lanes", $0 == 0 ? "yellow" : "white") }))
            var worst = 0.0
            drive.run(4)
            drive.onFrame = { _ in worst = max(worst, abs((drive.drawn.x + off) - (((drive.drawn.x + off) / 3.5).rounded() * 3.5))) }
            drive.run(6)
            XCTAssertEqual(drive.telemetry.cut?.count, 7)
            XCTAssertNil(drive.telemetry.choice?.lane)
            XCTAssertEqual(drive.drawn.x + off, 0, accuracy: 0.1, "GPS off by \(off)")
            XCTAssertLessThan(worst, 0.1, "and it stays there")
            // To the next lane: the camera's answer runs up to the line and starts again on its other side.
            let x = drive.x
            for i in 1...60 {
                let moved = 3.5 * Double(i) / 60
                drive.packet.heading = i < 60 ? atan(3.5 / 3 / 25) * 180 / .pi : 0
                drive.x = x + moved
                drive.packet.offCentre = moved > 1.75 ? moved - 3.5 : moved
                drive.run(0.05)
            }
            drive.run(4)
            XCTAssertEqual(drive.drawn.x + off, 3.5, accuracy: 0.15, "a real lane change, with GPS off by \(off)")
        }
    }

    /// The camera loses the lines in the middle of a lane change and finds them again in the next lane. The comma counts no crossing, but with the blinker on, the jump in the car's place says it.
    func testALaneChangeThatTheCameraLostSightOf() throws {
        for isWide in [true, false] {
            for off in [-1.2, 0, 1.2] {
                let drive = Drive(), detail = LaneDetail(), lanes = isWide ? 7 : 3
                drive.packet.speed = 21; drive.packet.width = 3.5; drive.packet.oneWay = true
                drive.packet.left = [Double](repeating: 1.75, count: 6); drive.packet.right = [Double](repeating: -1.75, count: 6)
                if isWide { drive.packet.lanesLeft = [6, 0, 6, 6, 6, 6]; drive.packet.lanesRight = [0, 6, 6, 6, 6, 6] }
                else { drive.packet.total = 3; drive.packet.sameWay = 3; drive.packet.lanesLeft = [6, 6, 0, 6, 6, 6]; drive.packet.lanesRight = [0, 6, 6, 6, 6, 6] }
                drive.telemetry.laneDetail = detail
                drive.run(0.1)
                // the car starts in the middle of the lane at 0, which has `lanes - 1` or two lanes to its left
                let left = isWide ? 4.0 : 2
                detail.add(tile: "a", bounds: everywhere, features: road((0...lanes).map { (3.5 * (Double($0) - left - 0.5) - off, $0 == lanes ? "edge" : "lanes", "white") }))
                drive.run(8)
                XCTAssertEqual(drive.drawn.x + off, 0, accuracy: 0.15)
                XCTAssertEqual(drive.telemetry.choice?.lane, isWide ? nil : 2)
                let x = drive.x
                var crossings = 0, was = true
                drive.onFrame = { _ in let isRight = drive.drawn.x + off > -1.75; if isRight != was { crossings += 1; was = isRight } }
                drive.packet.leftBlinker = true
                for i in 1...80 {
                    let share = Double(i) / 80, moved = -3.5 * share
                    drive.x = x + moved
                    drive.packet.heading = -atan(3.5 / 4 / 21) * 180 / .pi
                    let isLost = share > 0.2 && share < 0.7
                    drive.packet.leftProbability = isLost ? 0.02 : 0.9; drive.packet.rightProbability = isLost ? 0.02 : 0.9
                    drive.packet.offCentre = isLost ? -0.7 : share < 0.5 ? moved : moved + 3.5
                    drive.run(0.05)
                }
                drive.packet.heading = 0; drive.packet.offCentre = 0; drive.packet.leftBlinker = false
                drive.run(4)
                XCTAssertEqual(drive.drawn.x + off, -3.5, accuracy: 0.2, "in the next lane, with GPS off by \(off)")
                XCTAssertEqual(drive.telemetry.choice?.lane, isWide ? nil : 1)
                XCTAssertEqual(crossings, 1, "over the line once")
            }
        }
    }

    /// The bearing also gets corrected on a freeway wider than the comma can see across, and with one line in view.
    func testTheLinesCorrectTheBearingWithoutALane() throws {
        for hasRight in [true, false] {
            let drive = Drive(), detail = LaneDetail()
            drive.packet.speed = 25; drive.packet.width = 3.5; drive.packet.oneWay = true
            drive.packet.left = [Double](repeating: 1.75, count: 6); drive.packet.right = [Double](repeating: -1.75, count: 6)
            if !hasRight { drive.packet.rightProbability = 0.3; drive.packet.right = [Double](repeating: -3, count: 6) }
            drive.packet.lanesLeft = [6, 0, 6, 6, 6, 6]; drive.packet.lanesRight = [0, 6, 6, 6, 6, 6]
            drive.edit = { sent, _ in sent.heading -= 2 }
            drive.telemetry.laneDetail = detail
            drive.run(0.1)
            detail.add(tile: "a", bounds: everywhere, features: road((0...7).map { (3.5 * Double($0) - 12.25, $0 == 7 ? "edge" : "lanes", "white") }))
            drive.run(10)
            XCTAssertNil(drive.telemetry.choice?.lane)
            XCTAssertEqual(sin(try XCTUnwrap(drive.telemetry.drawn).h) * 180 / .pi, 0, accuracy: 0.2, "along the lane")
        }
    }

    private func arrow(_ x: Double, _ y: Double, _ degrees: Double, _ type: String = "straight") -> LaneDetail.Feature {
        .init(layer: "hd_road_point", properties: ["class": "road_marking", "type": type, "angle": degrees], shape: .point(ADASPoint(x: x, y: y)))
    }

    /// A junction from 0 to 30 m. Past it two lanes come towards us, with an island on their inner side and no yellow line until 60 m on.
    func testWhichWayTrafficGoesAtAStopLine() {
        let far = road([(-12, "edge", "white"), (-8.5, "lanes", "white"), (-5, "road_island", "white")], from: 30, to: 90) + road([(-3, "road_island", "white"), (0.5, "lanes", "white"), (4, "edge", "white")], from: 30, to: 90)
        func at(_ x: Double, _ y: Double, _ marks: [LaneDetail.Feature]) -> Bool? {
            let detail = LaneDetail()
            detail.add(tile: "a", bounds: everywhere, features: far + marks)
            return detail.isOncoming(at: DrivePose(x: x, y: y, h: 0), side: 1)
        }
        XCTAssertNil(at(-6.7, 33, []), "an island and no arrow say nothing")
        let arrows = [arrow(-6.7, 40, 180, "left"), arrow(-10.2, 41, 180), arrow(2.2, 45, 0)]
        for x in [-6.7, -10.2] { XCTAssertEqual(at(x, 33, arrows), true, "at the stop line") }
        XCTAssertEqual(at(-6.7, 28, arrows), true, "with its nose over it")
        XCTAssertEqual(at(-10.2, 33, [arrows[0]]), true, "the lane beside it has one")
        XCTAssertEqual(at(2.2, 45, arrows), false)
        XCTAssertNil(at(-6.7, 33, [arrow(2.2, 40, 180)]), "an arrow past the island is another road's")
        XCTAssertNil(at(-6.7, 33, [arrow(-6.7, 40, 90)]), "an arrow across is another street's")
        XCTAssertNil(at(-6.7, 33, [arrow(-6.7, 40, 180, "bicycle_lane_road_marking")]))
        XCTAssertNil(at(-6.7, 33, [arrow(-6.7, 85, 180)]), "too far on")
        // Yellow only begins 25 m past the car.
        let detail = LaneDetail()
        detail.add(tile: "a", bounds: everywhere, features: road([(-7, "edge", "white"), (0, "edge", "white")], from: 30, to: 55) + road([(-7, "edge", "white"), (-3.5, "lanes", "white"), (0, "lanes", "yellow"), (3.5, "edge", "white")], from: 55, to: 120))
        XCTAssertEqual(detail.isOncoming(at: DrivePose(x: -1.75, y: 32, h: 0), side: 1), true)
        // Arrows and lines that disagree.
        detail.add(tile: "b", bounds: everywhere, features: [arrow(-1.75, 62, 0), arrow(-1.75, 60, 0)] + road([(-300, "edge", "white"), (-296, "edge", "white")]))
        XCTAssertNil(detail.isOncoming(at: DrivePose(x: -1.75, y: 60, h: 0), side: 1))
    }

    /// Two cars wait at the far side of the junction, facing us. Nothing but the arrows says so.
    func testCarsAtTheirStopLineFaceUs() {
        let drive = Drive(), detail = LaneDetail()
        drive.packet.speed = 0
        drive.telemetry.laneDetail = detail
        drive.run(0.1)
        detail.add(tile: "a", bounds: everywhere, features: road([(-12, "edge", "white"), (-8.5, "lanes", "white"), (-5, "road_island", "white")], from: 28, to: 120)
            + road([(-3, "road_island", "white"), (0.5, "lanes", "white"), (4, "edge", "white")], from: 28, to: 120) + [arrow(-6.7, 40, 180, "left"), arrow(-10.2, 40, 180)])
        drive.packet.tracks = [(id: 1, kind: 2, distance: 26, left: 6.7, speed: 1.4), (id: 2, kind: 2, distance: 26, left: 10.2, speed: 1.9), (id: 3, kind: 2, distance: 30, left: -2.2, speed: 0)]
        var turns = 0, last: [Bool] = []
        drive.onFrame = { _ in
            let next = drive.telemetry.smoothed?.cars.map(\.isOncoming) ?? []
            if next.count == last.count, next != last { turns += 1 }
            last = next
        }
        drive.run(3)
        XCTAssertEqual(drive.telemetry.smoothed?.cars.map(\.isOncoming), [true, true, false])
        XCTAssertLessThan(turns, 3, "each turns once, as it appears")
        XCTAssertEqual(drive.telemetry.smoothed?.cars.first?.lanesNote, "towards us")
    }

    /// A bridge 6 m up crosses the road. Its deck hides what is behind and under it, seen from the camera, and nothing before it.
    func testABridgeHidesWhatIsUnderIt() throws {
        let detail = LaneDetail(), deck = [(-50.0, 20.0), (50, 20), (50, 32), (-50, 32), (-50, 20)].map { ADASPoint(x: $0.0, y: $0.1) }
        detail.add(tile: "a", bounds: everywhere, features: road([(-3.5, "edge", "white"), (3.5, "edge", "white")]) + [
            .init(layer: "hd_road_polygon", properties: ["class": "bridge", "3d_elevation_id": "up"], shape: .polygons([[deck]])),
            .init(layer: "hd_road_elevation", properties: ["3d_elevation_id": "up", "version": "1.0.1", "type": "curve_meta", "fixed_height": 60_000.0], shape: .polygons([]))])
        let eye = ADASEye(place: ADASPoint(x: 0, y: -30), height: 14)
        func hides(_ y: Double, _ z: Double = 0.1) -> Bool { detail.isHidden(ADASPoint(x: 0, y: y), z: z, from: eye) }
        XCTAssertFalse(hides(10), "before the bridge")
        XCTAssertFalse(hides(48), "below the deck, and in view under it") // the sight line passes 6 m up at 15 m
        XCTAssertTrue(hides(66))
        XCTAssertFalse(hides(110), "seen over the bridge")
        XCTAssertFalse(hides(66, 6.1), "on the deck's own level")
        XCTAssertFalse(detail.isHidden(ADASPoint(x: 0, y: 66), z: 0, from: ADASEye(place: ADASPoint(x: 0, y: -30), height: 5)), "a camera under the deck")

        // So the lead's label goes with the lead.
        let drive = Drive()
        drive.packet.speed = 0
        drive.packet.tracks = [(id: 1, kind: 0, distance: 30, left: 0, speed: 0)]
        drive.run(2)
        let scale = ADASOverlayGeometry.Scale(latitude: 1, zoom: 20, pitch: 70, height: 240), roads = LaneDetail()
        XCTAssertNotNil(ADASOverlayGeometry(drive.telemetry, scale: scale, stands: true, roads: roads).cars.first?.distance, "no bridge")
        let car = try XCTUnwrap(ADASOverlayGeometry(drive.telemetry, scale: scale).cars.first), from = scale.eye(behind: drive.telemetry.drawn!, on: 0)
        let share = (4 - 1.2) / (from.height - 1.2), middle = car.place.y + (from.place.y - car.place.y) * share // where the line of sight to its roof is 4 m up
        let low = [(-9.0, middle - 2), (9, middle - 2), (9, middle + 2), (-9, middle + 2), (-9, middle - 2)].map { ADASPoint(x: $0.0, y: $0.1) }
        roads.add(tile: "a", bounds: everywhere, features: [.init(layer: "hd_road_polygon", properties: ["class": "bridge", "3d_elevation_id": "up"], shape: .polygons([[low]])),
            .init(layer: "hd_road_elevation", properties: ["3d_elevation_id": "up", "version": "1.0.1", "type": "curve_meta", "fixed_height": 40_000.0], shape: .polygons([]))])
        XCTAssertGreaterThan(from.height, 5.5)
        XCTAssertNil(ADASOverlayGeometry(drive.telemetry, scale: scale, stands: true, roads: roads).cars.first?.distance)
        XCTAssertEqual(ADASOverlayGeometry(drive.telemetry, scale: scale, stands: true, roads: roads).cars.count, 1, "the car itself stays, and the bridge covers it")
    }

    func testWhichWayTrafficGoes() {
        let detail = LaneDetail()
        detail.use(ADASPlane(latitude: 1, longitude: 1))
        // two lanes each way with a double yellow line between them, then a lane between two yellow lines, then a freeway's other half
        detail.add(tile: "a", bounds: everywhere, features: road([(-7, "edge", "white"), (-3.5, "lanes", "white"), (-0.1, "lanes", "yellow"), (0.1, "lanes", "yellow"), (3.5, "lanes", "white"), (7, "edge", "white")], from: 0, to: 100)
            + road([(-5.2, "edge", "white"), (-1.7, "lanes", "yellow"), (1.7, "lanes", "yellow"), (5.2, "edge", "white")], from: 200, to: 300))
        func at(_ x: Double, _ y: Double, h: Double = 0, side: Double = 1) -> Bool? { detail.isOncoming(at: DrivePose(x: x, y: y, h: h), side: side) }
        for x in [-5.2, -1.8] { XCTAssertEqual(at(x, 50), true) }
        for x in [1.8, 5.2] { XCTAssertEqual(at(x, 50), false) }
        XCTAssertEqual(at(-1.8, 50, h: .pi), false, "seen from the other side")
        XCTAssertEqual(at(-1.8, 50, side: -1), false, "where they drive on the left")
        XCTAssertEqual(at(-1.8, -5), true, "waiting just before the lines begin")
        XCTAssertNil(at(-1.8, 150), "no lines")
        XCTAssertNil(at(0, 250), "a lane for turning left from both sides")
        XCTAssertEqual(at(-3.4, 250), true)
        XCTAssertNil(at(-1.8, 50, h: .pi / 2), "a street across")
    }

    func testCarsThatComeTheOtherWayFaceUs() throws {
        let scale = ADASOverlayGeometry.Scale(latitude: 1, zoom: 19, pitch: 70, height: 240)
        /// Whether each car faces us, nearest first.
        func faces(_ drive: Drive) -> [Bool] {
            let g = ADASOverlayGeometry(drive.telemetry, scale: scale), h = drive.telemetry.drawn!.h
            return g.cars.sorted { $0.place.y < $1.place.y }.map { cos($0.heading - h) < -0.8 }
        }
        // One comes towards us, one drives ahead of us, one stands, and one stands far off to the side, where radar has it roll away.
        let drive = Drive()
        drive.packet.speed = 10
        drive.packet.tracks = [(id: 1, kind: 2, distance: 45, left: 4, speed: -18), (id: 2, kind: 2, distance: 20, left: -3.5, speed: 1), (id: 3, kind: 2, distance: 60, left: -7, speed: -10), (id: 4, kind: 2, distance: 5, left: 9, speed: -7)]
        drive.run(0.2)
        XCTAssertEqual(faces(drive), [false, false, true, false], "already while it appears")
        drive.run(0.8)
        XCTAssertEqual(faces(drive), [false, false, true, false])
        var turns = 0, last = faces(drive)
        drive.onFrame = { _ in let next = faces(drive); if next != last { turns += 1; last = next } }
        for i in 0..<60 { // it stops, and its speed is noisy
            drive.packet.tracks[0].speed = -10 + [2.0, -1, 0.5, 3, -3][i % 5]
            drive.run(0.05)
        }
        XCTAssertEqual(turns, 0, "it stays as it was")

        // The same cars standing at a light, with yellow lines between the two ways.
        let still = Drive(), detail = LaneDetail()
        still.packet.speed = 0
        still.telemetry.laneDetail = detail
        still.run(0.1)
        detail.add(tile: "a", bounds: everywhere, features: road([(-8.75, "edge", "white"), (-5.25, "lanes", "white"), (-1.75, "lanes", "yellow"), (1.75, "lanes", "white"), (5.25, "edge", "white")]))
        still.packet.tracks = [(id: 1, kind: 2, distance: 25, left: 3.5, speed: 0.4), (id: 2, kind: 2, distance: 20, left: -3.5, speed: 0), (id: 3, kind: 2, distance: 10, left: 7, speed: 0.1)]
        still.run(2)
        XCTAssertEqual(faces(still), [true, false, true])
        turns = 0; last = faces(still)
        still.onFrame = { _ in let next = faces(still); if next != last { turns += 1; last = next } }
        still.packet.tracks[0].speed = 5 // it does drive our way after all
        still.run(2)
        XCTAssertEqual(faces(still), [true, false, false])
        XCTAssertEqual(turns, 1, "it turns around once")
    }

    func testWhenToReadLanes() {
        let plane = ADASPlane(latitude: 1, longitude: 1), zoom = 17 // a tile is 305 m wide
        func tile(_ x: Double, _ y: Double) -> LaneDetailReader.Tile {
            let key = LaneDetailTiles.ahead(of: DrivePose(x: x, y: y, h: 0), on: plane, zoom: zoom).sorted { $0 > $1 }[0].split(separator: "/").map { Int($0)! }
            return .init(zoom: key[0], x: key[1], y: key[2])
        }
        var reader = LaneDetailReader(), known: Set<String> = []
        func wants(_ now: Double, _ y: Double, patient: Bool = true) -> Bool { reader.wants(at: now, from: DrivePose(x: 0, y: y, h: 0), on: plane, known: known, isPatient: patient) }
        XCTAssertTrue(wants(0, 0), "nothing is known yet")
        reader.came(tile(0, 0))
        reader.ask(at: 0, from: DrivePose(x: 0, y: 0, h: 0), on: plane)
        reader.answered(known: known)
        XCTAssertFalse(wants(0.5, 0), "just asked")
        XCTAssertFalse(wants(2, 60), "nothing came, and the road ahead was blank a moment ago")
        var later = reader
        XCTAssertTrue(later.wants(at: 5.2, from: DrivePose(x: 0, y: 60, h: 0), on: plane, known: known, isPatient: true), "tiles can also come from memory without a word")
        reader.came(tile(0, 3000))
        XCTAssertFalse(wants(2.5, 60), "far away, so it can wait")
        XCTAssertTrue(wants(2.7, 60, patient: false), "unless the app draws from it")
        reader.came(tile(0, 200))
        XCTAssertTrue(wants(3, 60), "near")
        reader.ask(at: 3, from: DrivePose(x: 0, y: 60, h: 0), on: plane)
        known = LaneDetailTiles.ahead(of: DrivePose(x: 0, y: 60, h: 0), on: plane, zoom: zoom).union(LaneDetailTiles.ahead(of: DrivePose(x: 0, y: 200, h: 0), on: plane, zoom: zoom))
        reader.answered(known: known)
        XCTAssertFalse(wants(9, 200), "all of it is known")
        reader.came(nil)
        XCTAssertTrue(wants(9.2, 200), "something came that the map didn't name")
    }

    // MARK: Heights

    /// A road along x at y, or along y at x when it runs north, 8 m wide unless told otherwise. One height, a curve, on the ground, or raised with no heights.
    private struct Road {
        var from = 0.0, to = 700.0, y = 0.0, half = 4.0, isNorth = false
        var id: String?
        var flat: Double?
        var curve: ((Double) -> Double)?
    }
    private static let size = 100.0
    private static func ramp(_ x: Double) -> Double { max(0, min(8, (x - 60) * 0.05)) }
    private let up = Road(to: 300, id: "7", curve: ADASLaneDetailTests.ramp), deck = Road(from: 300, id: "9", flat: 8), street = Road(from: 110)
    private func edit(_ road: Road, _ change: (inout Road) -> Void) -> Road { var road = road; change(&road); return road }

    private func tiles(_ roads: [Road]) -> [(key: String, column: Int, box: LaneDetail.Box, features: [LaneDetail.Feature])] {
        var found: [String: (column: Int, features: [LaneDetail.Feature])] = [:]
        for road in roads {
            var k = Int((road.from / Self.size).rounded(.down))
            while Double(k) * Self.size < road.to {
                let a = max(road.from, Double(k) * Self.size), b = min(road.to, Double(k + 1) * Self.size)
                defer { k += 1 }
                if b <= a { continue }
                func p(_ along: Double, _ off: Double) -> ADASPoint { road.isNorth ? ADASPoint(x: road.y + off, y: along) : ADASPoint(x: along, y: road.y + off) }
                let key = road.isNorth ? "n\(road.y),\(k)" : "\(k)", column = road.isNorth ? Int((road.y / Self.size).rounded(.down)) : k
                let id: [String: Any] = road.id.map { ["3d_elevation_id": $0] } ?? [:]
                func with(_ more: [String: Any]) -> [String: Any] { id.merging(more) { $1 } }
                var add: [LaneDetail.Feature] = [
                    .init(layer: "hd_road_polygon", properties: with(["class": "road"]), shape: .polygons([[[p(a, -road.half), p(b, -road.half), p(b, road.half), p(a, road.half), p(a, -road.half)]]])),
                    .init(layer: "hd_road_line", properties: with(["class": "edge", "line_type": "solid"]), shape: .lines([[p(a, road.half), p(b, road.half)]])),
                ]
                if road.id != nil, let flat = road.flat { add.append(.init(layer: "hd_road_elevation", properties: with(["version": "1.0.1", "type": "curve_meta", "fixed_height": flat * 1e4]), shape: .polygons([]))) }
                else if road.id != nil, let curve = road.curve {
                    var s = a, i = 0
                    while s <= b { // numbered from 0 again in every tile
                        add.append(.init(layer: "hd_road_elevation", properties: with(["version": "1.0.1", "type": "curve_point", "elevation_idx": i, "height": (curve(s) * 1e4).rounded()]), shape: .point(p(s, 0))))
                        s += 10; i += 1
                    }
                }
                found[key, default: (column, [])].features += add
            }
        }
        return found.sorted { $0.key < $1.key }.map { key, tile in
            (key, tile.column, .init(minX: Double(tile.column) * Self.size, minY: -1e4, maxX: Double(tile.column + 1) * Self.size, maxY: 1e4), tile.features)
        }
    }

    /// Drives east and returns the height at every metre.
    private func drive(_ roads: [Road], _ from: Int, _ to: Int, at y: (Double) -> Double = { _ in 0 }, late: (Int) -> Double = { _ in 0 }, before: ClosedRange<Int>? = nil) -> [Int: Double] {
        let detail = LaneDetail(), tiles = tiles(roads)
        var out: [Int: Double] = [:]
        func run(_ range: ClosedRange<Int>) {
            detail.restart()
            for x in range {
                for tile in tiles where late(tile.column) <= Double(x) && !detail.has(tile: tile.key) { detail.add(tile: tile.key, bounds: tile.box, features: tile.features) }
                let pose = DrivePose(x: Double(x), y: y(Double(x)), h: .pi / 2)
                detail.follow(pose)
                let here = detail.height ?? 0
                out[x] = detail.height(at: pose, near: here, within: 6) ?? here
            }
        }
        if let before { run(before); out = [:] }
        run(from...to)
        return out
    }
    private func check(_ got: [Int: Double], _ message: String, line: UInt = #line, _ want: (Double) -> Double?) {
        let worst = got.compactMap { x, z in want(Double(x)).map { abs($0 - z) } }.max() ?? 99
        XCTAssertLessThan(worst, 0.6, message, line: line)
    }

    func testHeightsAcrossTiles() {
        check(drive([Road(id: "9", flat: 8)], 0, 690), "one height, several tiles") { _ in 8 }
        check(drive([up], 0, 290), "a curve numbered again in every tile", Self.ramp)
        check(drive([up, deck, street], 0, 690), "a ramp onto a highway over a street", Self.ramp)
    }
    func testMissingRoadAndHeights() {
        check(drive([up, edit(deck) { $0.from = 340 }, edit(street) { $0.to = 295 }], 0, 690), "40 m missing where they join", Self.ramp)
        check(drive([up, edit(deck) { $0.from = 325 }, street], 0, 690), "missing with a street below", Self.ramp)
        check(drive([up, deck, Road(from: 700, to: 800, id: "11"), Road(from: 800, to: 900, id: "9", flat: 8)], 0, 890), "one tile with no heights", Self.ramp)
    }
    func testBridgesAndEdges() {
        check(drive([Road(), Road(from: -50, to: 50, y: 250, isNorth: true, id: "5", flat: 7)], 0, 690), "under a bridge") { _ in 0 }
        check(drive([Road(), Road(from: 100, id: "9", flat: 8)], 0, 690), "a street under a highway") { _ in 0 }
        check(drive([up, deck, edit(street) { $0.half = 20 }], 0, 690, at: { $0 > 400 && $0 < 450 ? 6 : 0 }), "2 m off the edge of the highway", Self.ramp)
    }
    /// What we draw from the lanes: every line that belongs to a road we can see, our own road on top, and nothing from under a bridge.
    func testDrawing() {
        func p(_ x: Double, _ y: Double) -> ADASPoint { ADASPoint(x: x, y: y) }
        func box(_ x: Double, _ y: Double, _ w: Double, _ h: Double) -> [ADASPoint] { [p(x, y), p(x + w, y), p(x + w, y + h), p(x, y + h), p(x, y)] }
        func road(_ ring: [ADASPoint], _ id: Double? = nil, kind: String = "road") -> LaneDetail.Feature { .init(layer: "hd_road_polygon", properties: ["class": kind].merging(id.map { ["3d_elevation_id": $0] } ?? [:]) { $1 }, shape: .polygons([[ring]])) }
        func line(_ points: [ADASPoint], _ type: String, _ color: String = "white", _ id: Double? = nil, kind: String = "lanes") -> LaneDetail.Feature { .init(layer: "hd_road_line", properties: ["class": kind, "line_type": type, "color": color].merging(id.map { ["3d_elevation_id": $0] } ?? [:]) { $1 }, shape: .lines([points])) }
        let detail = LaneDetail(), car = DrivePose(x: 2, y: 0, h: 0) // north on a street, under a bridge at 60 m that runs east
        detail.add(tile: "a", bounds: .init(minX: -200, minY: -200, maxX: 200, maxY: 200), features: [
            road(box(-7, -100, 14, 250)), road(box(-1, 90, 2, 20), kind: "road_island"),
            line([p(3.5, -90), p(3.5, 0), p(3.5, 90)], "dashed"), line([p(0, -90), p(0, 90)], "solid", "yellow"), line([p(7, -90), p(7, 90)], "solid", kind: "edge"),
            road(box(-100, 60, 200, 12), 5), line([p(-90, 66), p(90, 66)], "dashed", "white", 5),
            .init(layer: "hd_road_elevation", properties: ["3d_elevation_id": 5.0, "version": "1.0.1", "type": "fixed", "fixed_height": 7e4], shape: .lines([[]])),
            road(box(-100, 120, 200, 8)), line([p(10, 124), p(90, 124)], "solid"),
        ])
        for y in stride(from: -40.0, through: 0, by: 4) { detail.follow(DrivePose(x: 2, y: y, h: 0)) }
        let d = detail.drawing(around: car, path: [Double](repeating: 0, count: 8))
        XCTAssertEqual(d.ownRoad.count, 1)
        XCTAssertEqual(d.road.count, 2, "the bridge and the street across")
        XCTAssertEqual(d.ownMarks[.yellow]?.count, 1)
        XCTAssertEqual(d.ownMarks[.island]?.count, nil)
        XCTAssertEqual(d.marks[.island]?.count, 1)
        let dashes = d.ownMarks[.white] ?? []
        XCTAssertEqual(dashes.flatMap { $0 }.map(\.x).max() ?? 0, 3.575, accuracy: 0.001)
        XCTAssertEqual(dashes.filter { $0.allSatisfy { abs($0.x - 3.5) < 0.1 } }.count, 20, "3 m in every 9 along 180 m")
        XCTAssertFalse(dashes.contains { $0.contains { $0.x > 6 } && $0.contains { $0.x < 8 } && $0.allSatisfy { $0.y < 100 } }, "no curb lines")
        XCTAssertEqual(d.marks[.white]?.count, 21, "the bridge's own dashes, under our street, and the line across")
        XCTAssertTrue(d.covers(car.point))
        XCTAssertFalse(d.covers(p(20, 0)))

        for y in stride(from: 0.0, through: 60, by: 4) { detail.follow(DrivePose(x: 90, y: 200 + y, h: 0)) } // away from every road
        XCTAssertTrue(LaneDetail().drawing(around: car, path: [Double](repeating: 0, count: 8)).isEmpty)
    }
    func testLateTilesAndJumps() {
        check(drive([up, deck, street], 0, 690, late: { $0 >= 1 ? Double($0) * Self.size + 60 : 0 }), "tiles 60 m late") { x in
            x.truncatingRemainder(dividingBy: Self.size) > 62 || x < Self.size ? Self.ramp(x) : nil
        }
        check(drive([up, deck, street], 0, 100, before: 0...650), "a jump back to the street", Self.ramp)
        check(drive([up, deck, street], 0, 690, before: 0...40), "and forward to the highway", Self.ramp)
    }
    func testHeightsNeverLookAhead() {
        let whole = drive([up, deck, street], 0, 690)
        for end in [90, 210, 333, 505] { for (x, z) in drive([up, deck, street], 0, end) { XCTAssertEqual(z, whole[x], "stopped at \(end) m") } }
    }
}

/// What the map answers about its lanes, sorted back into tiles, and the climb onto a raised road.
final class ADASLaneTileTests: XCTestCase {
    /// Tiles at zoom 17 near 1 N 1 E, at sea.
    private let plane = ADASPlane(latitude: 1, longitude: 1), zoom = 17
    private var corner: (x: Int, y: Int) {
        let n = pow(2, Double(zoom)), s = sin(1 * Double.pi / 180)
        return (Int((1.0 / 360 + 0.5) * n), Int((0.5 - log((1 + s) / (1 - s)) / (4 * .pi)) * n))
    }
    /// A place in a tile, from 0 to 1 across and down.
    private func place(_ x: Int, _ y: Int, _ across: Double, _ down: Double) -> LaneDetailPiece.Place {
        let box = LaneDetailTile(zoom: zoom, x: corner.x + x, y: corner.y + y, pieces: []).box(on: plane)
        let at = plane.coordinate(ADASPoint(x: ADASMath.lerp(box.minX, box.maxX, across), y: ADASMath.lerp(box.maxY, box.minY, down)))
        return .init(longitude: at.longitude, latitude: at.latitude)
    }
    /// A raised road across a tile and a little past it, numbered from 0, with `height` in metres.
    private func road(_ x: Int, _ y: Int, height: Double, points: Int = 4) -> [LaneDetailPiece] {
        (0..<points).map { i in
            LaneDetailPiece(layer: "hd_road_elevation", properties: ["3d_elevation_id": 7.0, "version": "1.0.1", "type": "curve_point", "elevation_idx": Double(i), "height": (height + Double(i)) * 1e4],
                            shape: .point(place(x, y, -1 + 3 * Double(i) / Double(points - 1), 0.5)))
        } + [
            LaneDetailPiece(layer: "hd_road_polygon", properties: ["class": "road", "3d_elevation_id": 7.0], shape: .polygons([[[place(x, y, -0.05, 0.4), place(x, y, 1.05, 0.4), place(x, y, 1.05, 0.6), place(x, y, -0.05, 0.6), place(x, y, -0.05, 0.4)]]])),
            LaneDetailPiece(layer: "hd_road_line", properties: ["class": "edge"], shape: .lines([[place(x, y, -0.5, 0.4), place(x, y, 1.5, 0.4)]])), // lines reach half a tile further
        ]
    }
    private func keys(_ tiles: [LaneDetailTile]) -> [String] { tiles.map { "\($0.x - corner.x),\($0.y - corner.y):\($0.pieces.count)" } }

    func testTilesAhead() {
        let from = place(0, 0, 0.9, 0.5), at = plane.point(latitude: from.latitude, longitude: from.longitude)
        let keys = LaneDetailTiles.ahead(of: DrivePose(x: at.x, y: at.y, h: .pi / 2), on: plane, zoom: zoom) // east, and a tile is 305 m wide
        XCTAssertEqual(keys, ["17/\(corner.x)/\(corner.y)", "17/\(corner.x + 1)/\(corner.y)"])
        let known = LaneDetailTiles.split(road(0, 0, height: 2) + road(1, 0, height: 5), zooms: [zoom])
        XCTAssertTrue(keys.isSubset(of: Set(known.map(\.key))), "the same names as the answers get")
    }

    func testPiecesGoBackToTheirTiles() {
        let answer = road(0, 0, height: 2) + road(1, 0, height: 5) + road(1, 1, height: 9)
        XCTAssertEqual(keys(LaneDetailTiles.split(answer, zooms: [zoom])), ["0,0:6", "1,0:6", "1,1:6"])
        XCTAssertEqual(keys(LaneDetailTiles.split(answer, zooms: [])), ["0,0:6", "1,0:6", "1,1:6"], "without knowing the zoom")
        XCTAssertEqual(LaneDetailTiles.split([]).count, 0)
        // In another order nobody can say which heights belong together.
        XCTAssertTrue(LaneDetailTiles.split(answer.filter { $0.layer != "hd_road_line" } + answer.filter { $0.layer == "hd_road_line" }, zooms: [zoom]).count == 3)
        XCTAssertTrue(LaneDetailTiles.split(LaneDetailTiles.layers.flatMap { layer in answer.filter { $0.layer == layer } }, zooms: [zoom]).isEmpty)
        // A tile with no road of its own holds the ends of its neighbours' lines. They add nothing.
        let ends = [LaneDetailPiece(layer: "hd_road_line", properties: ["class": "edge"], shape: .lines([[place(2, 1, -0.05, 0.4), place(2, 1, 0.4, 0.4)]]))]
        XCTAssertEqual(LaneDetailTiles.split(ends + answer).count, 3)
    }

    /// What a Mapbox filter gives for a piece. Only the parts of the language that the app uses.
    private func value(_ e: Any, _ piece: LaneDetailPiece) -> Any? {
        guard let list = e as? [Any], let name = list.first as? String else { return e }
        func at(_ i: Int) -> Any? { value(list[i], piece) }
        func number(_ any: Any?) -> Double? { any as? Double ?? (any as? Int).map(Double.init) ?? (any as? String).flatMap(Double.init) }
        switch name {
        case "get": return piece.properties[list[1] as! String]
        case "to-string": return at(1).map { "\($0)" } ?? ""
        case "to-number": return number(at(1)) ?? number(at(2))
        case "length": return Double((at(1) as! String).count)
        case "coalesce": return list.dropFirst().lazy.compactMap { self.value($0, piece) }.first
        case "%": return number(at(1))!.truncatingRemainder(dividingBy: number(at(2))!)
        case "==", "!=":
            let a = at(1), b = at(2), same = (a as? String).map { $0 == b as? String } ?? (number(a) != nil && number(a) == number(b))
            return same == (name == "==")
        case "has": return piece.properties[list[1] as! String] != nil
        case "!": return !(at(1) as! Bool)
        case "any": return list.dropFirst().contains { self.value($0, piece) as! Bool }
        case "all": return list.dropFirst().allSatisfy { self.value($0, piece) as! Bool }
        case "match": return (at(1) as? String).map { (list[2] as! [String]).contains($0) } ?? false ? at(3) : at(4)
        default: fatalError(name)
        }
    }

    /// Asked for in parts and put together again, the answer is the same as in one go, also when a tile comes in or goes on the way.
    func testLanesInParts() throws {
        func more(_ x: Int, _ id: Double) -> [LaneDetailPiece] {
            road(x, 0, height: Double(x), points: 4) + (0..<6).map { LaneDetailPiece(layer: "hd_road_line", properties: ["class": "lanes", "3d_elevation_id": id + Double($0)], shape: .lines([[place(x, 0, Double($0) / 9, 0.45), place(x, 0, Double($0) / 9, 0.55)]])) }
                + [("road_marking", "left", 90.0), ("road_marking", "bicycle_lane_road_marking", 91), ("tree", "", 3)].map { LaneDetailPiece(layer: "hd_road_point", properties: ["class": $0.0, "type": $0.1, "angle": $0.2], shape: .point(place(x, 0, 0.5, 0.5))) }
        }
        // `split` gives the real order, and the filter needs the type that real surfaces have.
        let tiles = (0..<4).map { x in
            more(x, Double(10 * x)).map { $0.layer == "hd_road_polygon" ? LaneDetailPiece(layer: $0.layer, properties: $0.properties.merging(["type": "drive"]) { a, _ in a }, shape: $0.shape) : $0 }
        }
        let filter = { (piece: LaneDetailPiece, filter: [Any]) in self.value(filter, piece) as! Bool }
        func names(_ pieces: [LaneDetailPiece]) -> [String: [String]] {
            Dictionary(uniqueKeysWithValues: LaneDetailTiles.split(pieces, zooms: [zoom]).map { ($0.key, $0.pieces.map { "\($0.layer) \($0.properties["elevation_idx"] ?? "") \($0.shape)" }.sorted()) })
        }
        let whole = tiles.flatMap { $0 }, used = whole.filter(LaneDetailParts.uses)
        XCTAssertEqual(whole.filter { filter($0, LaneDetailParts.whole) }.count, whole.count - 4, "without the trees")
        XCTAssertEqual(names(used).count, 4)
        for n in 2...12 {
            let parts = (0..<n).map { i in whole.filter { filter($0, LaneDetailParts.filter(i, of: n)) } }
            XCTAssertEqual(parts.reduce(0) { $0 + $1.count }, used.count + (n - 1) * 4, "each once, and the surfaces in every part")
            XCTAssertEqual(names(try XCTUnwrap(LaneDetailParts.join(parts))), names(used))
            // The second tile is dropped halfway, and the last one comes in.
            let changing = (0..<n).map { i in (i < n / 2 ? tiles.dropLast().flatMap { $0 } : (tiles.prefix(1) + tiles.dropFirst(2)).flatMap { $0 }).filter { filter($0, LaneDetailParts.filter(i, of: n)) } }
            let kept = names(try XCTUnwrap(LaneDetailParts.join(changing)))
            XCTAssertEqual(kept.count, 2)
            for (key, pieces) in kept { XCTAssertEqual(pieces, names(used)[key]) }
        }
        // A tile with heights and no surface, right before another on the same road: nobody can tell their heights apart in every part.
        let blind = tiles[1].filter { $0.layer != "hd_road_polygon" }, mixed = tiles[0] + blind + tiles[2]
        XCTAssertNil(LaneDetailParts.join((0..<12).map { i in mixed.filter { filter($0, LaneDetailParts.filter(i, of: 12)) } }))
        XCTAssertNil(LaneDetailParts.join([[], []])?.first)
        XCTAssertEqual(LaneDetailParts.count(shapes: 200, surfaces: 20), 1)
        XCTAssertEqual(LaneDetailParts.count(shapes: 1000, surfaces: 100), 6)
        XCTAssertEqual(LaneDetailParts.count(shapes: 9000, surfaces: 900), 12)
    }

    func testHeightsFromTheAnswer() {
        let detail = LaneDetail()
        detail.use(plane)
        for tile in LaneDetailTiles.split(road(0, 0, height: 2) + road(1, 0, height: 5), zooms: [zoom]) { detail.add(tile: tile.key, bounds: tile.box(on: plane), features: tile.features(on: plane)) }
        XCTAssertEqual(detail.tileCount, 2)
        let left = place(0, 0, 0.5, 0.5), at = plane.point(latitude: left.latitude, longitude: left.longitude)
        detail.follow(DrivePose(x: at.x, y: at.y, h: .pi / 2))
        XCTAssertTrue(detail.isHere)
        XCTAssertEqual(detail.height ?? 0, 3.5, accuracy: 0.05)
        detail.use(ADASPlane(latitude: 1.1, longitude: 1))
        XCTAssertEqual(detail.tileCount, 0, "measured from somewhere else, they have to be read again")
    }

    func testFindsTheTilesInTheStyle() throws {
        func style(_ value: [String: Any]) throws -> Data { try JSONSerialization.data(withJSONObject: value) }
        let inner: [String: Any] = ["sources": ["a": ["type": "vector", "url": "mapbox://made.up-roads"], "b": ["type": "vector", "url": "mapbox://made.up-lanes"]],
                                    "layers": [["id": "1", "source": "a", "source-layer": "road"], ["id": "2", "type": "background"], ["id": "3", "source": "b", "source-layer": "hd_road_polygon"]]]
        XCTAssertEqual(LaneDetailTiles.source(in: try style(inner)), "mapbox://made.up-lanes")
        XCTAssertEqual(LaneDetailTiles.source(in: try style(["imports": [["id": "basemap", "data": inner]]])), "mapbox://made.up-lanes")
        XCTAssertNil(LaneDetailTiles.source(in: try style(["sources": [:], "layers": [["id": "1", "source": "a", "source-layer": "road"]]])))
        XCTAssertNil(LaneDetailTiles.source(in: Data("no".utf8)))
        // No layer says so, but a source is named like them.
        let named: [String: Any] = ["sources": ["a": ["type": "vector", "url": "mapbox://made.up-roads"], "z": ["type": "vector", "url": "mapbox://made.up-hd-road-v9"]]]
        XCTAssertEqual(LaneDetailTiles.source(in: try style(named)), "mapbox://made.up-hd-road-v9")
        XCTAssertEqual(LaneDetailTiles.names(in: try style(["imports": [["id": "basemap", "data": named], ["id": "other"]]])), "a, z, import other")
    }

    func testTheCameraClimbsWithTheRoad() {
        var lift = ADASLift()
        XCTAssertFalse(lift.isRaised)
        XCTAssertEqual(lift.camera(distance: 40, pitch: 70).zoom, 0, accuracy: 1e-12)
        lift.step(to: (8, (0...20).map { Double($0) * 0.1 }), dt: 0, jumps: true)
        XCTAssertEqual(lift.at(0), 8)
        XCTAssertEqual(lift.at(52.5), 9.05, accuracy: 1e-9)
        XCTAssertEqual(lift.at(-5), 7.9, accuracy: 1e-9)
        // The camera itself: 8 m higher than before, over the same spot.
        let pitch = 70.0 * .pi / 180, before = 40.0, view = lift.camera(distance: before, pitch: 70), after = before / pow(2, view.zoom)
        XCTAssertEqual(after * cos(pitch), before * cos(pitch) + 8, accuracy: 1e-9)
        XCTAssertEqual(view.ahead - after * sin(pitch), -before * sin(pitch), accuracy: 1e-9)
        for _ in 0..<120 { lift.step(to: nil, dt: 1.0 / 60) }
        XCTAssertFalse(lift.isRaised, "back on the ground")
        lift.step(to: (-5, [0]), dt: 0, jumps: true)
        XCTAssertEqual(lift.ground, 0, "a sunken road keeps the overlay at street level")
    }

    func testTheRouteStartsInOurLaneAndJoinsTheRoad() throws {
        // 200 m north, then a loop to the right that crosses its own start.
        var line = [ADASPoint(x: 0, y: 0), ADASPoint(x: 0, y: 200)]
        for i in 1...27 { let a = Double(i) * .pi / 18; line.append(ADASPoint(x: 60 - 60 * cos(a), y: 200 + 60 * sin(a))) }
        line.append(ADASPoint(x: -300, y: 140))
        let route = try XCTUnwrap(ADASRoute(line.map { let at = plane.coordinate($0); return (at.latitude, at.longitude) }, plane: plane))
        let pose = DrivePose(x: 4, y: 20, h: 0), shown = ADASRouteLine(route, at: pose)
        XCTAssertNil(shown.heights)
        XCTAssertEqual(shown.points[1].x, 4, accuracy: 0.05, "in our lane")
        XCTAssertEqual(shown.points[17].x, 0, accuracy: 0.05, "and on the router's line 130 m on")
        for (a, b) in zip(shown.points, shown.points.dropFirst()) { XCTAssertEqual(a.distance(to: b), 8, accuracy: 1.2, "even steps, for the heights") }
        XCTAssertEqual(try XCTUnwrap(route.snap(DrivePose(x: 0, y: 140, h: -.pi / 2))).along, route.length - 300, accuracy: 3, "westbound where the loop crosses the road")
        XCTAssertEqual(try XCTUnwrap(route.snap(DrivePose(x: 0, y: 140, h: 0))).along, 140, accuracy: 0.1, "northbound at the same place")
        XCTAssertTrue(ADASRouteLine(route, at: DrivePose(x: 80, y: 20, h: 0)).points.isEmpty, "not on the route")
        XCTAssertTrue(ADASRouteLine(route, at: DrivePose(x: 0, y: 20, h: .pi)).points.isEmpty, "the wrong way")
        var lift = ADASLift()
        lift.step(to: (6, [Double](repeating: 0, count: 21)), dt: 0, jumps: true)
        let raised = ADASRouteLine(route, at: pose, lift: lift) { at, near in at.y > 150 ? near - 0.3 : nil }
        let heights = try XCTUnwrap(raised.heights)
        XCTAssertEqual(heights.count, raised.points.count)
        XCTAssertEqual(heights[2], 6.05, accuracy: 1e-9)
        for (a, b) in zip(heights, heights.dropFirst()) { XCTAssertLessThan(abs(b - a), 0.31) }
        XCTAssertLessThan(try XCTUnwrap(heights.last), 5)
        let eye = ADASEye(place: pose.place(ahead: -25, left: 0), height: 15), pieces = raised.pieces(from: eye)
        XCTAssertTrue(shown.pieces(from: eye).isEmpty)
        for (a, b) in zip(pieces, pieces.dropFirst()) {
            XCTAssertEqual(seen(a.ring[1], a, eye).distance(to: seen(b.ring[0], b, eye)), 0, accuracy: 1e-6)
            XCTAssertLessThan(abs((b.height ?? 0) - (a.height ?? 0)), 0.05)
        }
    }

    /// The router's line turns a right angle at a street corner. The band has to go round it as a car does, from wherever the car is.
    func testTheRouteBendsAtAStreetCorner() throws {
        let line = [ADASPoint(x: 0, y: 0), ADASPoint(x: 0, y: 100), ADASPoint(x: 300, y: 100)]
        let route = try XCTUnwrap(ADASRoute(line.map { let at = plane.coordinate($0); return (at.latitude, at.longitude) }, plane: plane))
        for (y, right) in [(20.0, 5.0), (85, 5), (92, 5), (92, -3), (96, 2)] {
            let shown = ADASRouteLine(route, at: DrivePose(x: right, y: y, h: 0)).points, ways = zip(shown, shown.dropFirst()).map { atan2($1.x - $0.x, $1.y - $0.y) }
            XCTAssertLessThan(zip(ways, ways.dropFirst()).map { abs(ADASMath.turn($0, $1)) }.max() ?? 9, 0.6, "no corner in it at \(y)")
            XCTAssertLessThan(zip(shown, shown.dropFirst()).map { a, b in // the car is on it
                let u = ADASMath.clamp(((right - a.x) * (b.x - a.x) + (y - a.y) * (b.y - a.y)) / pow(a.distance(to: b), 2), 0, 1)
                return hypot(right - a.x - (b.x - a.x) * u, y - a.y - (b.y - a.y) * u)
            }.min() ?? 9, 0.3)
            XCTAssertEqual(shown.last?.y ?? 0, 100, accuracy: 0.1)
        }
    }

    func testCardsAtTheSideLeaveTheRestToTheRoad() {
        let map = CGRect(x: 0, y: 0, width: 874, height: 402)
        let column = ADASCardColumn(column: CGRect(x: 74, y: 12, width: 310, height: 301), map: map)
        XCTAssertEqual(column.middle, (396 + 874) / 2, "between the cards and the edge")
        XCTAssertEqual(column.below, 77, "the tab bar")
        XCTAssertEqual(ADASCardColumn(column: CGRect(x: 490, y: 12, width: 310, height: 301), map: map).middle, 478 / 2, "from right to left")
    }

    /// Where a corner of a lifted shape shows on the ground behind it, for a camera there.
    private func seen(_ p: ADASPoint, _ shape: ADASShape, _ eye: ADASEye) -> ADASPoint {
        let share = eye.height / (eye.height - (shape.height ?? 0))
        return ADASPoint(x: eye.place.x + (p.x - eye.place.x) * share, y: eye.place.y + (p.y - eye.place.y) * share)
    }

    func testARaisedRoadLiftsEverything() {
        let telemetry = ADASTelemetry()
        var packet = Packet()
        packet.tracks = [(id: 1, kind: 1, distance: 30, left: 0, speed: 0), (id: 2, kind: 2, distance: 40, left: 4, speed: -35)] // one of them comes towards us
        for i in 0..<40 {
            packet.sequence = i; packet.milliseconds = 1000 + i * 50
            if let frame = ADASFrame(packet.data) { telemetry.take(frame, at: 10 + Double(i) * 0.05) }
            telemetry.step(to: 10.02 + Double(i) * 0.05)
        }
        let scale = ADASOverlayGeometry.Scale(latitude: 1, zoom: 20, pitch: 70, height: 240)
        let flat = ADASOverlayGeometry(telemetry, scale: scale)
        var lift = ADASLift()
        lift.step(to: (8, (0...20).map { Double($0) * 0.2 }), dt: 0, jumps: true)
        let raised = ADASOverlayGeometry(telemetry, scale: scale, lift: lift)
        XCTAssertTrue(flat.shapes.allSatisfy { $0.height == nil })
        // Lifted a hand's width, so that a bridge above hides it, and from the camera it looks just the same.
        let stands = ADASOverlayGeometry(telemetry, scale: scale, stands: true), from = scale.eye(behind: telemetry.drawn!, on: 0)
        XCTAssertEqual(stands.shapes.map(\.kind), flat.shapes.map(\.kind))
        XCTAssertTrue(stands.shapes.allSatisfy { (0.05...0.2).contains($0.height ?? 0) })
        for (up, down) in zip(stands.shapes, flat.shapes) {
            for (p, q) in zip(up.ring, down.ring) {
                let share = from.height / (from.height - (up.height ?? 0)) // on to the ground along the line of sight
                XCTAssertEqual(from.place.x + (p.x - from.place.x) * share, q.x, accuracy: 1e-6)
                XCTAssertEqual(from.place.y + (p.y - from.place.y) * share, q.y, accuracy: 1e-6)
            }
        }
        for g in [stands, ADASOverlayGeometry(telemetry, scale: scale, lift: { var lift = ADASLift(); lift.step(to: (8, []), dt: 0, jumps: true); return lift }())] {
            XCTAssertTrue(g.shapes.allSatisfy { (0..<ADASShape.tiers).contains($0.tier) })
            for oval in [ADASShape.Kind.shade] { XCTAssertEqual(Set(g.shapes.filter { $0.kind == oval }.map(\.tier)).count, 3, "one on another, so a layer each") }
            XCTAssertLessThan(g.shapes.filter { $0.kind == .path }.map(\.tier).max()!, g.shapes.filter { $0.kind == .shade }.map(\.tier).min()!)
        }
        XCTAssertGreaterThan(flat.shapes.count, 20)
        XCTAssertEqual(Set(raised.shapes.map(\.kind.rawValue)), Set(flat.shapes.map(\.kind.rawValue)), "the same picture")
        XCTAssertTrue(raised.shapes.allSatisfy { ($0.height ?? 0) > 7.5 })
        let path = raised.shapes.filter { $0.kind == .path }, eye = scale.eye(behind: telemetry.drawn!, on: lift.ground)
        XCTAssertEqual(atan2(eye.place.distance(to: telemetry.drawn!.point), eye.height - 8) * 180 / .pi, 70, accuracy: 1e-6)
        for (a, b) in zip(path, path.dropFirst()) {
            for (end, start) in [(1, 0), (2, 3)] { XCTAssertEqual(seen(a.ring[end], a, eye).distance(to: seen(b.ring[start], b, eye)), 0, accuracy: 1e-6, "no gap between two steps, and no overlap") }
            XCTAssertLessThan((b.height ?? 0) - (a.height ?? 0), ADASOverlayGeometry.rise + 1e-9, "no steps to see")
        }
        for shape in path { XCTAssertGreaterThan((shape.height ?? 0) - lift.at(shape.ring[1].y - (telemetry.drawn?.y ?? 0)), 0.08, "above the road") }
        XCTAssertLessThan(path.count, 60, "no more pieces than it takes")
        XCTAssertEqual(raised.cars.first?.height ?? 0, lift.at(30 + 1.52 + 2.4), accuracy: 0.3)
        let shade = raised.shapes.filter { $0.kind == .shade }
        XCTAssertGreaterThan(shade.count, 3)
        XCTAssertEqual(telemetry.smoothed?.cars.map(\.isOncoming), [false, true])
        for shape in shade { XCTAssertEqual((shape.height ?? 0) - lift.at(shape.ring.map(\.y).reduce(0, +) / Double(shape.ring.count) - (telemetry.drawn?.y ?? 0)), 0.08, accuracy: 0.1, "the shadow lies on the slope") }
        XCTAssertEqual(flat.cars.first?.height, 0)
    }
}

#if canImport(MapKit)
/// Only in Xcode: the app's own route decoder keeps Mapbox's lanes.
final class ADASRouteLaneTests: XCTestCase {
    func testRouteKeepsLanes() throws {
        let points = [[1.0, 1.0], [1.0, 1.001], [1.0, 1.002]]
        func step(_ points: [[Double]], _ intersections: [[String: Any]]) -> [String: Any] {
            ["geometry": ["coordinates": points], "distance": 100.0, "duration": 10.0, "maneuver": ["instruction": "Continue"], "intersections": intersections]
        }
        let crossing: [String: Any] = ["geometry_index": 1, "location": points[1], "bearings": [0, 90, 180], "lanes": [["valid": true], ["valid": true], ["valid": false]]]
        let odd: [String: Any] = ["geometry_index": 2, "location": points[2], "lanes": "unknown", "stop_sign": true]
        let answer: [String: Any] = ["routes": [["distance": 200.0, "duration": 20.0, "geometry": ["coordinates": points],
                                                 "legs": [["summary": "", "steps": [step(points, [crossing, odd]), step([points[2], points[2]], [])]]]]]]
        let route = try XCTUnwrap(PhoneRoute.decodeMapboxRoutes(JSONSerialization.data(withJSONObject: answer)).first)
        XCTAssertEqual(route.laneStops, [.init(index: 1, lanes: 3, isJunction: true), .init(index: 2, lanes: 0, isJunction: true)])
        XCTAssertEqual(route.junctions.map(\.labels), ["stop sign"], "lanes in a form we don't know don't hide the stop sign")
    }

    func testCarModelsAreInTheApp() throws {
        for name in ["own-car", "own-car-braking", "other-car"] {
            let url = try XCTUnwrap(Bundle.main.url(forResource: name, withExtension: "glb"), "\(name).glb is missing from the app")
            XCTAssertEqual(try Data(contentsOf: url).prefix(4), Data("glTF".utf8))
        }
    }
}
#endif
