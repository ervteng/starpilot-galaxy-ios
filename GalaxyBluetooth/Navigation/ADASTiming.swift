import Foundation

/// The parts of our work on the main thread, for ADASTiming.
enum ADASTimedPart: String, CaseIterable {
    case packets, position, lanes, tiles, height, camera, road, route, shapes, sending
}

/// What else can happen in a frame that comes late.
enum ADASTimedEvent: String, CaseIterable {
    /// Our own part took over 5 ms, and Mapbox's drawing over 10 ms.
    case ownWork, mapFrame
    /// Mapbox handed over its lanes, new ones were sorted in, tiles of the map came in, SwiftUI went through the map's view, and a packet came over 10 ms late.
    case lanesCame, lanesSorted, tilesCame, viewUpdate, latePacket
}

#if DEBUG
/// Where the time goes while a drive plays, for `capture.py timing`. Off until that asks. All times are in seconds.
struct ADASTiming {
    typealias Part = ADASTimedPart
    struct Share { var total = 0.0, worst = 0.0, count = 0 }

    private(set) var shares: [Part: Share] = [:]
    /// All of our own work for one frame.
    private(set) var own = Share()
    /// When each frame began.
    private var frames: [Double] = []
    private var events: [(kind: ADASTimedEvent, from: Double, to: Double)] = []
    private var started: Double
    private var delays: [(at: Double, behind: Double)] = []
    /// Frames that Mapbox finished, answers about its lanes and how long they took, and how often SwiftUI went through the map's view again.
    private(set) var mapFrames = 0, viewUpdates = 0
    var sources = 0
    /// The wait for one part of Mapbox's lanes, and for all of them with our sorting in the background.
    private(set) var reads = Share(), wholeReads = Share()
    private var shapesRead = 0, mostShapes = 0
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
    mutating func add(_ part: Part, _ seconds: Double, at end: Double = 0) {
        Self.add(seconds, to: &shares[part, default: Share()])
        if part == .tiles { note(.lanesSorted, from: end - seconds, to: end) }
    }
    mutating func addLanes(wait: Double, shapes: Int) {
        Self.add(wait, to: &reads)
        shapesRead += shapes
        mostShapes = max(mostShapes, shapes)
    }
    mutating func addRead(whole: Double) { Self.add(whole, to: &wholeReads) }
    mutating func note(_ kind: ADASTimedEvent, from start: Double, to end: Double) { events.append((kind, start, end)) }
    mutating func addView(at now: Double) { viewUpdates += 1; note(.viewUpdate, from: now, to: now) }
    mutating func addMapFrame(from start: Double, to end: Double) {
        mapFrames += 1
        if end - start > 0.010 { note(.mapFrame, from: start, to: end) }
    }
    /// One frame of the overlay, from when the screen asked for it until our part was done.
    mutating func addFrame(from start: Double, to end: Double) {
        frames.append(start)
        Self.add(end - start, to: &own)
        if end - start > 0.005 { note(.ownWork, from: start, to: end) }
    }
    /// `behind` is our clock minus the comma's when a packet had been read. The quickest one counts as on time.
    mutating func addPacket(behind: Double, at now: Double) { delays.append((now, behind)) }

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

    /// Frames that came over 25 ms after the one before, how long ago, and what happened in between. And for each thing in how many late frames and in how many others it happened.
    private func lateFrames(at now: Double, least: Double) -> (frames: [[String: Any]], with: [String: [Int]]) {
        let all = events + delays.filter { $0.behind - least > 0.010 }.map { (.latePacket, $0.at, $0.at) }
        let isLate = zip(frames, frames.dropFirst()).map { $1 - $0 > 0.025 }
        var found: [Int: Set<String>] = [:], seen: [String: Set<Int>] = [:]
        for event in all {
            // the last frame that began before it ended, and back to the one that it began in
            var low = 0, high = frames.count
            while low < high { let middle = (low + high) / 2; if frames[middle] <= event.to { low = middle + 1 } else { high = middle } }
            var i = low - 1
            while i >= 0, i + 1 < frames.count, frames[i + 1] > event.from {
                seen[event.kind.rawValue, default: []].insert(i)
                if isLate[i] { found[i, default: []].insert(event.kind.rawValue) }
                i -= 1
            }
        }
        let late = isLate.indices.filter { isLate[$0] }.map { i -> [String: Any] in
            ["ago": ((now - frames[i]) * 1000).rounded() / 1000, "ms": ((frames[i + 1] - frames[i]) * 1e4).rounded() / 10, "with": (found[i] ?? []).sorted()]
        }
        return (late, seen.mapValues { all in let late = all.filter { isLate[$0] }.count; return [late, all.count - late] })
    }

    /// Milliseconds, and nothing about where the drive is.
    func summary(at now: Double) -> [String: Any] {
        func ms(_ seconds: Double) -> Double { (seconds * 1e5).rounded() / 100 }
        func middle(_ values: [Double]) -> Double { values.isEmpty ? 0 : values.sorted()[values.count / 2] }
        let seconds = max(0.001, now - started), frames = max(1, own.count), behind = delays.map(\.behind), least = behind.min() ?? 0
        let gaps = zip(self.frames, self.frames.dropFirst()).map { $1 - $0 }, late = lateFrames(at: now, least: least)
        var isChecked = false
        assert({ isChecked = true; return true }()) // left out of optimised code
        return [
            "seconds": (seconds * 10).rounded() / 10, "optimised": !isChecked,
            "frames": own.count, "fps": (Double(own.count) / seconds * 10).rounded() / 10, "mapFps": (Double(mapFrames) / seconds * 10).rounded() / 10,
            "gapMiddle": ms(middle(gaps)), "gapWorst": ms(gaps.max() ?? 0), "gapsOver25": gaps.filter { $0 > 0.025 }.count, "gapsOver50": gaps.filter { $0 > 0.05 }.count,
            "own": ms(own.total / Double(frames)), "ownWorst": ms(own.worst),
            // The mean of each part is for one frame, so that they add up. Its worst is for one time that it ran.
            "parts": Dictionary(uniqueKeysWithValues: shares.map { ($0.key.rawValue, [ms($0.value.total / Double(frames)), ms($0.value.worst)]) }),
            "packets": delays.count, "lateMiddle": ms(middle(behind) - least), "lateWorst": ms((behind.max() ?? 0) - least),
            "sources": (Double(sources) / Double(frames) * 10).rounded() / 10, "viewUpdates": viewUpdates,
            "shapesLate": ms(middle(waits)), "shapesLateWorst": ms(waits.max() ?? 0),
            "uneven": (middle(offs.map(abs)) * 1000).rounded() / 10, "unevenWorst": ((offs.map(abs).max() ?? 0) * 1000).rounded() / 10,
            "laneReads": wholeReads.count, "laneParts": reads.count, "laneReadWorst": ms(reads.worst), "laneReadWhole": ms(wholeReads.worst),
            "laneShapes": shapesRead / max(1, reads.count), "laneShapesMost": mostShapes,
            "late": late.frames, "lateWith": late.with, "map": map,
        ]
    }
}
#endif
