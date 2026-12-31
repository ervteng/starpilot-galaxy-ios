import Foundation

/// The parts of our work on the main thread, for ADASTiming.
enum ADASTimedPart: String, CaseIterable {
    case packets, position, lanes, tiles, height, camera, road, route, shapes, sending
}

#if DEBUG
/// Where the time goes while a drive plays, for `capture.py timing`. Off until that asks. All times are in seconds.
struct ADASTiming {
    typealias Part = ADASTimedPart
    struct Share { var total = 0.0, worst = 0.0, count = 0 }

    private(set) var shares: [Part: Share] = [:]
    /// All of our own work for one frame.
    private(set) var own = Share()
    private var gaps: [Double] = []
    private var lastFrame: Double?
    private var started: Double
    private var delays: [Double] = []
    /// Frames that Mapbox finished, answers about its lanes and how long they took, and how often SwiftUI went through the map's view again.
    var mapFrames = 0, viewUpdates = 0, sources = 0
    private(set) var reads = Share()
    /// When each lot of shapes was handed to Mapbox, and how long until it had read them.
    private var sent: [Double] = []
    private var waits: [Double] = []
    /// How far the car moved along the road in a frame, less what its speed says, in metres.
    private var offs: [Double] = []
    private var lastStep: (pose: DrivePose, time: Double, speed: Double)?
    /// Mapbox's own figures, as it gave them last.
    var map: [String: Any] = [:]

    init(at now: Double) { started = now }

    private static func add(_ seconds: Double, to share: inout Share) {
        share.total += seconds
        share.worst = max(share.worst, seconds)
        share.count += 1
    }
    mutating func add(_ part: Part, _ seconds: Double) { Self.add(seconds, to: &shares[part, default: Share()]) }
    mutating func addRead(_ seconds: Double) { Self.add(seconds, to: &reads) }
    /// One frame of the overlay, from when the screen asked for it until our part was done.
    mutating func addFrame(from start: Double, to end: Double) {
        if let lastFrame { gaps.append(start - lastFrame) }
        lastFrame = start
        Self.add(end - start, to: &own)
    }
    /// `behind` is our clock minus the comma's when a packet had been read. The quickest one counts as on time.
    mutating func addPacket(behind: Double) { delays.append(behind) }

    mutating func send(at now: Double) -> String { sent.append(now); return "adas-\(sent.count - 1)" }
    mutating func loaded(_ id: String, at now: Double) {
        guard id.hasPrefix("adas-"), let i = Int(id.dropFirst(5)), sent.indices.contains(i), !sent[i].isNaN else { return }
        waits.append(now - sent[i])
        sent[i] = .nan // it can be told more than once
    }
    mutating func addStep(_ pose: DrivePose, speed: Double, at now: Double) {
        if let last = lastStep, now > last.time { offs.append((pose.x - last.pose.x) * sin(pose.h) + (pose.y - last.pose.y) * cos(pose.h) - last.speed * (now - last.time)) }
        lastStep = (pose, now, speed)
    }

    /// Milliseconds, and nothing about where the drive is.
    func summary(at now: Double) -> [String: Any] {
        func ms(_ seconds: Double) -> Double { (seconds * 1e5).rounded() / 100 }
        func middle(_ values: [Double]) -> Double { values.isEmpty ? 0 : values.sorted()[values.count / 2] }
        let seconds = max(0.001, now - started), frames = max(1, own.count), least = delays.min() ?? 0
        var isChecked = false
        assert({ isChecked = true; return true }()) // left out of optimised code
        return [
            "seconds": (seconds * 10).rounded() / 10, "optimised": !isChecked,
            "frames": own.count, "fps": (Double(own.count) / seconds * 10).rounded() / 10, "mapFps": (Double(mapFrames) / seconds * 10).rounded() / 10,
            "gapMiddle": ms(middle(gaps)), "gapWorst": ms(gaps.max() ?? 0), "gapsOver25": gaps.filter { $0 > 0.025 }.count, "gapsOver50": gaps.filter { $0 > 0.05 }.count,
            "own": ms(own.total / Double(frames)), "ownWorst": ms(own.worst),
            // The mean of each part is for one frame, so that they add up. Its worst is for one time that it ran.
            "parts": Dictionary(uniqueKeysWithValues: shares.map { ($0.key.rawValue, [ms($0.value.total / Double(frames)), ms($0.value.worst)]) }),
            "packets": delays.count, "lateMiddle": ms(middle(delays) - least), "lateWorst": ms((delays.max() ?? 0) - least),
            "sources": (Double(sources) / Double(frames) * 10).rounded() / 10, "viewUpdates": viewUpdates,
            "shapesLate": ms(middle(waits)), "shapesLateWorst": ms(waits.max() ?? 0),
            "uneven": (middle(offs.map(abs)) * 1000).rounded() / 10, "unevenWorst": ((offs.map(abs).max() ?? 0) * 1000).rounded() / 10,
            "laneReads": reads.count, "laneReadWorst": ms(reads.worst), "map": map,
        ]
    }
}
#endif
