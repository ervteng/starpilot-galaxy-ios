import Foundation

/// One `SPAD` v1 packet: what openpilot saw and planned in one camera frame, sent by the ADAS BLE Stream plugin on the comma.
/// The layout is section 2.1 of the plan in ervteng/starpilot-bt-vis. Distances are metres, and left is positive unless a name says otherwise.
struct ADASFrame: Equatable {
    struct Track: Equatable {
        enum Kind: UInt8 { case lead, secondLead, nearby }
        /// Shared by every car that only the camera sees, so it never identifies one.
        static let noID: UInt8 = 255
        let id: UInt8
        let kind: Kind
        /// From our front bumper.
        let distance: Double
        let left: Double
        /// Negative when closing.
        let speed: Double
        let probability: Double
    }

    /// How unlikely each number of lanes is on either side, scored on the comma. 0 is likely, -6 is ruled out.
    struct LaneEvidence: Equatable {
        /// 0 until a lane has been seen.
        let width: Double
        /// How far the car is to the right of its lane's centre.
        let right: Double
        let lanesLeft: [Double]
        let lanesRight: [Double]
        /// Lanes crossed to the right so far, plus 64 for every turn onto another road, modulo 256.
        let steps: Int
    }

    static let pathX: [Double] = [0, 5, 10, 18, 28, 40, 55, 75]
    static let laneX: [Double] = [0, 8, 16, 28, 44, 65]
    static let maximumTracks = 6

    let sequence: UInt16
    /// When the camera frame was taken, in seconds on the comma's own clock.
    let stamp: Double
    let engaged, leftBlinker, rightBlinker, changingLane, hasLanes, steering, hasWayOffset, hasPosition: Bool
    let speed: Double
    let latitude, longitude: Double
    /// Radians, clockwise from north.
    let heading: Double
    let path: [Double]
    let leftProbability, rightProbability: Double
    let leftLine, rightLine: [Double]
    let tracks: [Track]
    /// How far the planned path really reaches.
    let reach: Double
    /// How far the car is to the right of the mapped road line. On a one-way road the map gives no side, so this is only the distance.
    let wayOffset: Double
    let evidence: LaneEvidence
    /// The road's lanes in the comma's map.
    let mapRoad: LaneRoad?
    let oneWay: Bool
    /// 1 where traffic keeps right, -1 where it keeps left.
    let side: Double
    /// The driver is steering by hand.
    let driverSteers: Bool
    /// The car reports that its own brake lights are on, also when openpilot brakes. False if the comma can't tell.
    let brakeLights: Bool
    /// Radians a second to the right, or nil when the comma doesn't know.
    let yaw: Double?

    /// Nil unless the whole packet is there and is one this app understands. Extra bytes at the end are allowed.
    init?(_ data: Data) {
        let bytes = [UInt8](data)
        guard bytes.count >= 67, bytes[0] == 0x53, bytes[1] == 0x50, bytes[2] == 0x41, bytes[3] == 0x44, bytes[4] == 1 else { return nil }
        let count = Int(bytes[66])
        guard count <= Self.maximumTracks, bytes.count >= 90 + 10 * count else { return nil }
        func u16(_ at: Int) -> UInt16 { UInt16(bytes[at]) | UInt16(bytes[at + 1]) << 8 }
        func u32(_ at: Int) -> UInt32 { UInt32(u16(at)) | UInt32(u16(at + 2)) << 16 }
        func hundredths(_ at: Int) -> Double { Double(Int16(bitPattern: u16(at))) / 100 }
        func row(_ at: Int, _ count: Int) -> [Double] { (0..<count).map { hundredths(at + 2 * $0) } }

        let flags = bytes[5]
        engaged = flags & 1 != 0
        leftBlinker = flags & 2 != 0
        rightBlinker = flags & 4 != 0
        changingLane = flags & 8 != 0
        hasLanes = flags & 16 != 0
        steering = flags & 32 != 0
        hasWayOffset = flags & 64 != 0
        sequence = u16(6)
        stamp = Double(u32(8)) / 1000
        speed = hundredths(12)
        latitude = Double(Int32(bitPattern: u32(14))) / 1e7
        longitude = Double(Int32(bitPattern: u32(18))) / 1e7
        hasPosition = flags & 128 != 0 && abs(latitude) <= 90 && abs(longitude) <= 180
        heading = Double(u16(22)) / 100 * .pi / 180
        path = row(24, 8)
        leftProbability = Double(bytes[40]) / 255
        rightProbability = Double(bytes[41]) / 255
        leftLine = row(42, 6)
        rightLine = row(54, 6)
        tracks = (0..<count).compactMap { index in
            let at = 67 + 10 * index
            guard let kind = Track.Kind(rawValue: bytes[at + 1]) else { return nil }
            return Track(id: bytes[at], kind: kind, distance: hundredths(at + 2), left: hundredths(at + 4), speed: hundredths(at + 6), probability: Double(bytes[at + 8]) / 255)
        }
        let tail = 67 + 10 * count
        reach = Double(u16(tail)) / 100
        wayOffset = hundredths(tail + 2)
        func scores(_ at: Int) -> [Double] { (0..<6).map { -Double(bytes[at + $0]) / 20 } }
        evidence = LaneEvidence(width: Double(bytes[tail + 4]) / 50, right: Double(Int8(bitPattern: bytes[tail + 5])) / 50,
                                lanesLeft: scores(tail + 6), lanesRight: scores(tail + 12), steps: Int(bytes[tail + 18]))
        let way = bytes[tail + 20]
        oneWay = way & 16 != 0
        side = way & 32 != 0 ? -1 : 1
        driverSteers = way & 64 != 0
        brakeLights = way & 128 != 0
        mapRoad = LaneRoad.comma(total: Int(bytes[tail + 19]), sameWay: Int(way & 15), oneWay: oneWay)
        let turn = Int16(bitPattern: u16(tail + 21))
        yaw = turn == .min ? nil : Double(turn) / 100 * .pi / 180
    }
}

/// A drive saved as packets, for the replay player and the tests: `[dt_ms u16][length u16][SPAD bytes]`, repeated.
struct ADASLog {
    struct Entry {
        /// When the packet was sent, in seconds from the start of the log.
        let sent: Double
        let packet: Data
    }
    let entries: [Entry]
    var duration: Double { entries.last?.sent ?? 0 }

    init(entries: [Entry]) { self.entries = entries }

    init(_ data: Data) {
        let bytes = [UInt8](data)
        var at = 0, milliseconds = 0, found: [Entry] = []
        while at + 4 <= bytes.count {
            milliseconds += Int(bytes[at]) | Int(bytes[at + 1]) << 8
            let length = Int(bytes[at + 2]) | Int(bytes[at + 3]) << 8
            guard at + 4 + length <= bytes.count else { break }
            found.append(Entry(sent: Double(milliseconds) / 1000, packet: Data(bytes[(at + 4)..<(at + 4 + length)])))
            at += 4 + length
        }
        entries = found
    }
}
