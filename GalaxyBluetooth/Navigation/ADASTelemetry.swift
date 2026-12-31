import Foundation

/// Values worth tuning, with the plan's starting points (section 5.4). Smoothing shares are per 1/60 s.
struct ADASTuning: Equatable {
    enum Anchor: String, CaseIterable { case lane = "Lane", gps = "GPS only" }
    /// Blocks are plain raised shapes, for comparing frame rates. They also stand in if a car model can't be loaded.
    enum CarStyle: String, CaseIterable { case models = "Models", blocks = "Plain blocks" }
    /// Lanes drawn by this app from Mapbox's lane data, and a painted road where there is none. The other two are for comparing: the Standard style's own drawing of the lanes, and no lanes.
    enum Road: String, CaseIterable { case automatic = "Drawn by Mapbox", own = "Drawn by this app", painted = "Painted only" }
    enum CountSource: String, CaseIterable { case mapboxFirst = "Mapbox, then comma", commaOnly = "Comma only" }

    var anchor = Anchor.lane
    var countSource = CountSource.mapboxFirst
    var carStyle = CarStyle.models
    var road = Road.automatic
    var sideShare = 0.20
    var distanceShare = 0.28
    var showLaneAbove = 0.50
    var hideLaneBelow = 0.35
    var laneJump = 1.4
    /// Seconds without a packet until the overlay fades, and how long that takes.
    var hold = 0.75
    var fade = 0.5
    /// Warnings go sooner.
    var warnHold = 0.5
    /// The shortest delay from the comma's camera to this phone. A guess until it is measured.
    var bestDelay = 0.08
    var pose = PoseFilter.Tuning()

    var pathWidth = 1.7
    var pathTaper = 0.35
    var cameraCloser = 2.1
    var cameraPitch = 70.0
    /// How far down the screen the car sits.
    var carDown = 0.80
}

/// The phone's own GPS fix, used when the comma has none.
struct ADASPhoneFix: Equatable {
    /// On the same clock as packet arrivals.
    let time: Double
    let latitude, longitude: Double
    /// Radians, or nil when the phone doesn't know.
    let heading: Double?
    let speed: Double
    let accuracy: Double
}

/// Everything the overlay draws comes from here: the display position, the lane, and smoothed geometry in metres from that position.
///
/// It works only from packets, fixes and Mapbox answers that have already arrived. Remembering the last few seconds is fine. Nothing may look ahead,
/// and ADASCausalTests proves that it doesn't. It isn't thread-safe: the app uses it on the main queue.
final class ADASTelemetry {
    enum PositionSource: String { case none = "None", comma = "Comma", phone = "Phone" }
    struct Car {
        var distance, left, speed: Double
        /// 0 to 1.
        var opacity = 0.0
        var lead: Double
        /// 0 calm, 1 amber, 2 red. A visual cue, never a collision warning.
        var warning = 0.0
        var isParked = false
        /// It faces us. Drawn turned around.
        fileprivate(set) var isOncoming = false
        fileprivate(set) var isSeen = false
        /// What the lanes on the map say about its place, and whether they were asked yet.
        fileprivate var lanesSay: Bool?
        fileprivate var isLookedUp = false
        /// For the debug report: which way the lanes say that traffic goes here.
        var lanesNote: String { lanesSay.map { $0 ? "towards us" : "our way" } ?? (isLookedUp ? "nothing" : "not asked") }
        /// Its own driving has shown which way it faces, so the lanes no longer count.
        fileprivate var hasDriven = false
        fileprivate var hasTurned = false
        /// Seconds of evidence for the other way.
        fileprivate var doubt = 0.0

        /// `drives`: whether it drives towards us, or nil when it stands or nobody can tell. A car turns around as it appears, or once after that. Changing back takes a full second.
        fileprivate mutating func face(drives: Bool?, _ dt: Double) {
            guard let says = drives ?? (hasDriven || lead > 0.5 ? nil : lanesSay) else { doubt = max(0, doubt - dt); return }
            guard says != isOncoming else {
                doubt = 0
                if drives != nil { hasDriven = true }
                return
            }
            doubt += dt
            guard doubt >= (hasTurned ? 1 : lead > 0.5 ? 0.8 : opacity < 1 ? 0.1 : 0.4) else { return }
            isOncoming = says
            hasTurned = true
            hasDriven = hasDriven || drives != nil
            doubt = 0
        }
        /// For the drawing code, to keep one marker on one car.
        let marker: Int
    }
    struct Smoothed {
        var path, leftLine, rightLine: [Double]
        var leftProbability, rightProbability: Double
        var leftOpacity = 0.0, rightOpacity = 0.0
        var isLeftShown = false, isRightShown = false
        var reach, speed: Double
        /// 1 while openpilot steers, less while it is only engaged or the driver steers.
        var engaged: Double
        var steering: Double
        var blinker: Double
        var cars: [Car] = []
    }

    static let bumper = 1.52
    /// From the end of another car to its middle.
    static let halfCar = 2.4
    /// GPS and the lane can't be this far apart. If they are, the lane, the side or the map line is wrong, and the car stays where GPS has it.
    static let trust = 4.0

    var tuning: ADASTuning { didSet { filter.tuning = tuning.pose } }
    weak var roads: RoadLineSource?
    weak var laneDetail: LaneDetailSource?

    // What the drawing code and the debug screen read.
    private(set) var frame: ADASFrame?
    private(set) var smoothed: Smoothed?
    private(set) var opacity = 0.0
    private(set) var age = 0.0
    /// Our own brake lights, at once and without a fade. Dark when the data is too old to say.
    var brakeLights: Bool { frame?.brakeLights == true && age <= tuning.warnHold }
    private(set) var pose: DrivePose?
    private(set) var plane: ADASPlane?
    private(set) var positionSource = PositionSource.none
    private(set) var choice: LaneChooser.Choice?
    private(set) var roadLine: ADASRoadLine?
    private(set) var filter: PoseFilter
    private(set) var chooser = LaneChooser()
    private(set) var cut: LaneCut?
    /// How far right of the steadied position the car is drawn, and how far ahead of it after a corner.
    private(set) var shift: Double?
    private(set) var forward = 0.0
    /// The driver sets it while real lanes are on the map: only then may openpilot's lines go.
    var areLanesOnMap = false
    /// Off on the simulator link. The Mac moves the simulated phone along the same log, late and in steps, so it can't tell that the comma is wrong.
    var usesPhone = true
    /// 1 where the map shows the lane lines, so openpilot's can go.
    private(set) var mapDrawsLanes = 0.0
    private(set) var trail: [(pose: DrivePose, corner: Int)] = []
    /// The mapped line's distance by GPS, and seconds since the map last gave one.
    private(set) var nearLine: Double?
    private(set) var sinceMapped = 99.0
    /// Cars that stood beside us while we drove past: when, metres to the right, id.
    private(set) var curb: [(time: Double, right: Double, id: UInt8)] = []
    var corner: Int { chooser.corners }
    /// How many lanes to either side of ours other cars have used in the last few seconds, going our way or waiting beside us, and how far ahead they were.
    var lanesBeside: (left: Int, right: Int, farLeft: Double, farRight: Double) {
        let used = usedLanes.filter { $0.value.seconds >= 0.8 }
        func far(_ isMine: (Int) -> Bool) -> Double { used.filter { isMine($0.key) }.map(\.value.far).max() ?? 0 }
        return (used.keys.filter { $0 < 0 }.map(-).max() ?? 0, used.keys.filter { $0 > 0 }.max() ?? 0, far { $0 < 0 }, far { $0 > 0 })
    }
    /// By lane, counted to the right from ours.
    private var usedLanes: [Int: (seconds: Double, last: Double, far: Double)] = [:]
    private var usedSteps: Int?

    private var time: Double?
    private var arrived: Double?
    private var clocks: [(at: Double, gap: Double)] = []
    /// Our clock minus the comma's, as far as the quickest recent packet tells.
    private(set) var lag = 0.0
    private var phone: ADASPhoneFix?
    private var phoneUsed: Double?
    private var apartSince: Double?
    private var side = RoadSide()
    private var error: (value: Double, time: Double, seen: Double)?
    private var guess: Guess?
    private var turnedAt = -99.0
    private var oddCut: (count: Int, time: Double)?
    private var keptShift: (value: Double, lane: Int, lanes: Int, time: Double)?
    private var isInDrawnLane = false
    /// The shift to the lane that the car is drawn in while the comma can't tell which it is, and for how long another has fitted better.
    private var nearLane: (shift: Double, worse: Double, time: Double, index: Int, count: Int)?
    /// The lane change the driver signals: -1 to the left, 1 to the right. It counts for 2 s after the blinker.
    private var signal: (way: Int, until: Double)?
    /// When the camera lost the lane lines during a lane change.
    private var blindSince: Double?
    private var isBlind = false
    /// Lanes crossed to the right that the comma didn't count, and one of them that the drawn car hasn't followed yet.
    private var missed = 0
    private var crossed = 0
    private var shiftHeading: Double?
    /// How much further right the car points than its bearing says, in radians, from the lines the camera sees and the same lines on the map.
    private(set) var laneTurn = 0.0
    private var laneTurnNews: (time: Double, seen: Double)?
    private var shownTurn = 0.0
    private var drawnHeading: Double?
    private var cars: [(key: Int, car: Car)] = []
    private var nextMarker = 0
    private var lookedUp = 0
    private var commaOnly: Bool { tuning.countSource == .commaOnly }

    private enum Guess { case within(Double, Double), shift(Double) }

    init(tuning: ADASTuning = ADASTuning()) {
        self.tuning = tuning
        filter = PoseFilter(tuning.pose)
    }

    func reset() {
        let kept = (tuning, roads, laneDetail)
        frame = nil; smoothed = nil; opacity = 0; age = 0; pose = nil; plane = nil; positionSource = .none; choice = nil; roadLine = nil
        filter = PoseFilter(kept.0.pose); chooser = LaneChooser(); cut = nil; shift = nil; forward = 0; mapDrawsLanes = 0; areLanesOnMap = false; trail = []; nearLine = nil
        sinceMapped = 99; curb = []; time = nil; arrived = nil; clocks = []; lag = 0; phone = nil; phoneUsed = nil; apartSince = nil
        startAgain()
        cars = []
        kept.1?.restart()
        kept.2?.restart()
    }

    /// Another run of the comma's plugin. Its clock, counters and lane memory began again, but the car didn't move.
    private func startAgain() {
        side = RoadSide(); error = nil; guess = nil; turnedAt = -99; oddCut = nil; keptShift = nil; isInDrawnLane = false; nearLane = nil
        signal = nil; blindSince = nil; isBlind = false; missed = 0; crossed = 0
        usedLanes = [:]; usedSteps = nil
        shiftHeading = nil; drawnHeading = nil; laneTurn = 0; laneTurnNews = nil; shownTurn = 0; cut = nil; chooser = LaneChooser(); choice = nil; clocks = []; nearLine = nil; sinceMapped = 99
    }

    // MARK: Packets

    /// One packet arrives. Late and repeated ones are dropped.
    func take(_ next: ADASFrame, at now: Double) {
        var isNewRun = false
        if let last = frame, let arrived {
            let isNewer = (1...0x7fff).contains(Int(next.sequence &- last.sequence))
            if next.stamp <= last.stamp {
                guard isNewer || now - arrived > 2 else { return }
                isNewRun = true // the comma's clock went back
            } else if !isNewer, now - arrived <= 2 { return }
        }
        if isNewRun { startAgain(); frame = nil }
        let gap = frame.map { min(1, next.stamp - $0.stamp) } ?? 0
        noteLaneChange(next, after: frame)
        frame = next
        arrived = now

        // The two clocks are unrelated. The quickest packet of the last 30 s sets the difference.
        clocks.append((now, now - next.stamp))
        while clocks[0].at < now - 30 { clocks.removeFirst() }
        let newLag = (clocks.map(\.gap).min() ?? 0) - tuning.bestDelay
        if clocks.count == 1 { filter.shift(time: lag - newLag) }
        lag = newLag

        let fix = position(for: next, at: now)
        if let fix { filter.take(at: next.stamp, fix: fix.point, heading: fix.heading, speed: next.speed, yaw: next.yaw) }
        else if filter.time != nil { filter.take(at: next.stamp, fix: nil, heading: 0, speed: next.speed, yaw: next.yaw) }

        roadLine = nil
        var lineLanes = 0
        if !commaOnly, fix != nil, let plane, let found = roads?.road(at: now, pose: filter.pose, speed: next.speed, plane: plane) { roadLine = found.line; lineLanes = found.lanes }
        place(next, fix: fix?.point, lineLanes: lineLanes, gap: gap)
        turnWithLanes(next, gap: gap)
        lookUpLanes(next)
    }

    /// The camera can lose the lane lines halfway through a lane change and find them again in the next lane. The comma then counts no crossing.
    /// But the car's place in its lane jumps, and against the way it is going: from the left part of the old lane to the right part of the new one. With the blinker on, that is a crossing.
    private func noteLaneChange(_ next: ADASFrame, after last: ADASFrame?) {
        if next.leftBlinker != next.rightBlinker { signal = (next.leftBlinker ? -1 : 1, next.stamp + 2) }
        guard let way = signal.flatMap({ next.stamp < $0.until ? $0.way : nil }) else { signal = nil; blindSince = nil; isBlind = false; return }
        if min(next.leftProbability, next.rightProbability) < 0.3 { blindSince = blindSince ?? next.stamp } else { blindSince = nil }
        isBlind = next.speed > 2.5 && blindSince.map { next.stamp - $0 < 4 } ?? false
        guard let last, last.evidence.width > 0, next.evidence.steps == last.evidence.steps, (next.evidence.right - last.evidence.right) * Double(way) < -0.3 * next.evidence.width else { return }
        missed += way * Int(next.side)
        crossed = way * Int(next.side)
        signal = nil
        isBlind = false
    }

    /// Lanes crossed so far, with the ones that the comma missed.
    private func steps(_ f: ADASFrame) -> Int { (f.evidence.steps + missed) & 255 }

    /// Which way traffic goes where another car is. One car for each packet: new ones first, then in turn.
    private func lookUpLanes(_ f: ADASFrame) {
        guard let laneDetail, let drawn else { return }
        func wants(_ car: Car) -> Bool { car.isSeen && !car.hasDriven && car.lead < 0.5 }
        guard let i = cars.firstIndex(where: { wants($0.car) && !$0.car.isLookedUp }) ?? cars.indices.map({ ($0 + lookedUp + 1) % cars.count }).first(where: { wants(cars[$0].car) }) else { return }
        lookedUp = i
        let place = drawn.place(ahead: cars[i].car.distance + Self.bumper + Self.halfCar, left: cars[i].car.left)
        cars[i].car.lanesSay = laneDetail.isOncoming(at: DrivePose(x: place.x, y: place.y, h: drawn.h), side: f.side)
        cars[i].car.isLookedUp = true
    }

    func take(_ fix: ADASPhoneFix) {
        guard usesPhone, abs(fix.latitude) <= 90, abs(fix.longitude) <= 180, fix.accuracy >= 0, fix.time > phone?.time ?? -.infinity else { return }
        phone = fix
    }

    /// Which position to use for a packet: the comma's while it is there and agrees with a good phone, else the phone's.
    private func position(for next: ADASFrame, at now: Double) -> (point: ADASPoint, heading: Double)? {
        let phoneFix = phone.flatMap { now - $0.time <= 3 ? $0 : nil }
        if next.hasPosition {
            anchorPlane(next.latitude, next.longitude)
            let comma = plane!.point(latitude: next.latitude, longitude: next.longitude)
            var usePhone = false
            if let phoneFix, phoneFix.accuracy <= 15 {
                let there = moved(phoneFix, to: now)
                if there.distance(to: comma) > 30 { apartSince = apartSince ?? now } else { apartSince = nil }
                usePhone = apartSince.map { now - $0 >= 2 } ?? false
            } else { apartSince = nil }
            if !usePhone {
                use(.comma)
                return (comma, next.heading)
            }
        }
        guard let phoneFix else { return nil }
        anchorPlane(phoneFix.latitude, phoneFix.longitude)
        use(.phone)
        return (moved(phoneFix, to: next.stamp + lag), phoneFix.heading ?? filter.h)
    }

    /// The phone's fix, carried on with its own speed. Phones report about once a second.
    private func moved(_ fix: ADASPhoneFix, to now: Double) -> ADASPoint {
        let there = plane!.point(latitude: fix.latitude, longitude: fix.longitude), driven = max(0, fix.speed) * ADASMath.clamp(now - fix.time, 0, 3), h = fix.heading ?? filter.h
        return ADASPoint(x: there.x + sin(h) * driven, y: there.y + cos(h) * driven)
    }

    private func use(_ source: PositionSource) {
        guard source != positionSource else { return }
        positionSource = source
        filter = PoseFilter(tuning.pose) // the display position blends over, or jumps if they are far apart
        error = nil
        nearLine = nil
    }

    /// Metres are measured from a nearby origin. After a long drive it moves along, and everything remembered moves with it.
    private func anchorPlane(_ latitude: Double, _ longitude: Double) {
        guard let old = plane else {
            let new = ADASPlane(latitude: latitude, longitude: longitude)
            plane = new
            laneDetail?.use(new)
            return
        }
        let there = old.point(latitude: latitude, longitude: longitude)
        guard hypot(there.x, there.y) > 20_000 else { return }
        let new = ADASPlane(latitude: latitude, longitude: longitude)
        let move = ADASPoint(x: -there.x, y: -there.y)
        plane = new
        filter.shift(by: move)
        pose = pose.map { DrivePose(x: $0.x + move.x, y: $0.y + move.y, h: $0.h) }
        trail = trail.map { (DrivePose(x: $0.pose.x + move.x, y: $0.pose.y + move.y, h: $0.pose.h), $0.corner) }
        cut = nil
        roads?.restart()
        laneDetail?.restart()
        laneDetail?.use(new)
    }

    // MARK: Lane

    /// The lane for a packet, and how far the steadied position is from it.
    private func place(_ f: ADASFrame, fix: ADASPoint?, lineLanes: Int, gap: Double) {
        readDrawnLanes(f, hasPosition: fix != nil)
        var beside: Int?
        if let cut, isInDrawnLane {
            let off = cut.centres.map { abs($0 - cut.offset(of: filter.pose.point) - (shift ?? 0)) }
            let nearest = off.indices.min { off[$0] < off[$1] } ?? 0
            if off[nearest] < 1.4 { beside = f.side > 0 ? nearest : cut.count - 1 - nearest }
        }
        let count = cut.map { LaneRoad.drawn(sameWay: $0.count, comma: f.mapRoad) } ?? LaneRoad.mapbox(sameWay: lineLanes, comma: f.mapRoad)
        let corners = chooser.corners
        choice = chooser.update(at: f.stamp, evidence: f.evidence, steps: steps(f), mapbox: count, comma: f.mapRoad, side: f.side, beside: beside)
        if chooser.corners != corners { // on another road
            turnedAt = f.stamp
            cut = nil
            keptShift = nil
            nearLane = nil
            usedLanes = [:]
            readDrawnLanes(f, hasPosition: fix != nil)
            side = RoadSide()
            error = nil
            nearLine = nil
            sinceMapped = 99
        }
        if trail.last.map({ $0.pose.point.distance(to: filter.pose.point) > 2 }) ?? true {
            trail.append((filter.pose, chooser.corners))
            if trail.count > 30 { trail.removeFirst() }
        }

        // Distance to the mapped line by GPS. A one-way road gives no side, so RoadSide works it out.
        sinceMapped = f.hasWayOffset ? 0 : sinceMapped + gap
        var way = f.hasWayOffset ? f.wayOffset : nil
        if f.oneWay { way = choice.flatMap { choice in way.flatMap { side.pick(at: f.stamp, offset: choice.offset, distance: $0) } } }
        guess = choice != nil || chooser.road == nil || f.evidence.width == 0 ? nil : stayOnRoad(f, fix: fix)

        // The GPS error to the side: where the lane is, less where GPS says we are. Averaged, all of what there is at first and then a rolling window.
        var near: Double?
        if let way, let fix, !filter.isFixOff { near = way + slip(from: fix) }
        if let near { nearLine = near }
        guard let choice else { error = nil; return }
        if let near, abs(choice.offset - near) < Self.trust, chooser.wanted == nil, !(abs(filter.turnRate) * 45 > filter.speed) {
            let have = choice.offset - near
            var e = error ?? (have, f.stamp, 0)
            let dt = ADASMath.clamp(f.stamp - e.time, 0, 0.5)
            e.time = f.stamp
            e.seen = min(tuning.pose.shiftAverage, e.seen + dt)
            if f.speed > 0.3, e.seen > 0 { e.value += (have - e.value) * min(1, dt / e.seen) }
            error = e
        } else if let e = error, f.stamp - e.time > 10 { error = nil } // a gap in the map match or a corner: keep what we had for up to 10 s
    }

    /// How far the steadied position is to the right of a raw fix.
    private func slip(from fix: ADASPoint) -> Double { (filter.x - fix.x) * cos(filter.h) - (filter.y - fix.y) * sin(filter.h) }

    /// Mapbox's drawn lanes beside the car. Across a junction, where nothing is drawn, the last ones carry straight on for 40 m.
    private func readDrawnLanes(_ f: ADASFrame, hasPosition: Bool) {
        guard let laneDetail, !commaOnly else { cut = nil; return }
        var next: LaneCut?
        if hasPosition {
            laneDetail.follow(filter.pose)
            let allowed = f.mapRoad.map { [$0.sameWay, $0.otherSameWay].compactMap { $0 } } ?? chooser.road.map { [$0.sameWay] }
            next = laneDetail.cut(at: filter.pose, side: f.side, drawn: shift ?? 0, allowed: allowed)
        }
        if let next, let old = cut, next.count != old.count, f.stamp - turnedAt > 8, filter.pose.point.distance(to: old.pose.point) < 15 { // another number of lanes has to last half a second
            if oddCut?.count != next.count { oddCut = (next.count, f.stamp) }
            if let oddCut, f.stamp - oddCut.time < 0.5 { return }
        }
        if let next { cut = next; oddCut = nil }
        else if let old = cut, filter.pose.point.distance(to: old.pose.point) > 40 || cos(filter.h - old.pose.h) < 0.93 { cut = nil }
    }

    /// Before the lane is known, the car must still be in one of our lanes. On a one-way road it goes by which side fits the evidence so far, or does nothing.
    private func stayOnRoad(_ f: ADASFrame, fix: ADASPoint?) -> Guess? {
        guard let road = chooser.road else { return nil }
        let scores = LaneChooser.scores(road, f.evidence), top = scores.map(\.value).max() ?? 0
        let offsets = scores.map { f.side * (Double(road.total) / 2 - Double($0.lanes) + Double($0.lane) + 0.5) * f.evidence.width }
        let low = offsets.min() ?? 0, high = offsets.max() ?? 0
        func into(_ near: Double) -> Double { ADASMath.clamp(near, low, high) - near }
        if roadLine != nil { return .within(low, high) }
        guard f.hasWayOffset, let fix else { return nil }
        let slip = filter.isFixOff ? 0 : slip(from: fix)
        if !f.oneWay { return .shift(into(f.wayOffset + slip)) }
        let odds = scores.map { exp($0.value - top) }, sum = odds.reduce(0, +)
        let likely = zip(offsets, odds).reduce(0) { $0 + $1.0 * $1.1 / sum }
        let right = abs(likely - f.wayOffset), left = abs(likely + f.wayOffset)
        return abs(right - left) < 0.5 ? nil : .shift(ADASMath.clamp(into((right < left ? 1 : -1) * f.wayOffset + slip), -Self.trust, Self.trust))
    }

    /// GPS gives the direction of travel to about a degree. Forty metres ahead that is most of a metre, enough to put the lead on a lane line.
    /// The camera sees our lane's lines to a tenth of that, so where the map has the same lines, the angle between the two is the error.
    /// Averaged over the last 1.5 s. Without lines, as across a junction, it holds for 5 s and then lets go.
    private func turnWithLanes(_ f: ADASFrame, gap: Double) {
        if let angle = laneAngle(f) {
            let seen = min(1.5, (laneTurnNews?.seen ?? 0) + max(gap, 0.02))
            laneTurn += (angle - laneTurn) * min(1, max(gap, 0.02) / seen)
            laneTurnNews = (f.stamp, seen)
        } else if filter.isInCorner || laneTurnNews.map({ f.stamp - $0.time > 5 }) ?? true {
            laneTurn *= exp(-gap / 1.5)
            laneTurnNews = nil
        }
    }

    private func laneAngle(_ f: ADASFrame) -> Double? {
        guard let laneDetail, let cut, f.hasLanes, f.speed > 2, abs(filter.turnRate) < 0.06, !isBlind else { return nil }
        // Where the comma can't tell the lane, the one the car is drawn in will do. Neighbours run the same way.
        let lane: Int
        if isInDrawnLane, let known = choice?.lane, choice?.lanes == cut.count, chooser.wanted == nil { lane = known }
        else if let nearLane, nearLane.count == cut.count { lane = nearLane.index } else { return nil }
        // One line is enough: only its direction counts here, and half a lane more or less doesn't change that.
        let hasLeft = f.leftProbability > 0.5, hasRight = f.rightProbability > 0.5, half = (f.evidence.width > 0 ? f.evidence.width : 3.5) / 2
        guard hasLeft || hasRight else { return nil }
        func middle(_ x: Double) -> Double {
            let left = ADASMath.cubic(ADASFrame.laneX, f.leftLine, x), right = ADASMath.cubic(ADASFrame.laneX, f.rightLine, x)
            return hasLeft && hasRight ? (left + right) / 2 : hasLeft ? left - half : right + half
        }
        let p = filter.pose, right = shift ?? 0
        var points: [(x: Double, off: Double)] = []
        for x in [2.0, 9, 16, 23] {
            let seen = middle(x)
            let place = p.place(ahead: x, left: seen - right)
            guard let there = laneDetail.cut(at: DrivePose(x: place.x, y: place.y, h: p.h), side: f.side, drawn: 0, allowed: [cut.count]), there.count == cut.count else { continue }
            let off = (f.side > 0 ? there.centres : there.centres.reversed())[lane]
            if abs(off) < 1.6 { points.append((x, off)) }
        }
        guard points.count > 2, let first = points.first, let last = points.last, last.x - first.x > 12 else { return nil }
        let x = points.map(\.x).reduce(0, +) / Double(points.count), y = points.map(\.off).reduce(0, +) / Double(points.count)
        let angle = points.reduce(0) { $0 + ($1.x - x) * ($1.off - y) } / points.reduce(0) { $0 + ($1.x - x) * ($1.x - x) }
        return abs(angle) < 0.07 ? angle : nil // more than 4 degrees is another lane or road, not an error
    }

    private enum Goal { case none, shift(Double) }

    /// Where Mapbox's drawn lanes say the car belongs, as metres to the right of the position.
    private func drawnLaneGoal(_ p: DrivePose, _ f: ADASFrame) -> Goal {
        isInDrawnLane = false
        // Between two lanes, with no line in view. Speed, bearing and GPS take the car over. The old place in the old lane would hold it back.
        if isBlind, let shift { return .shift(shift) }
        let known = choice?.lane
        guard let cut, !cut.centres.isEmpty else {
            // No lines. GPS is off by about as much as when there were some, so keep that for up to 10 s.
            nearLane = nil
            if let kept = keptShift, kept.lane == known, kept.lanes == choice?.lanes, f.stamp - kept.time < 10 { return .shift(kept.value) }
            return .none
        }
        let at = cut.offset(of: p.point), centres = f.side > 0 ? cut.centres : cut.centres.reversed()
        if let known, choice?.lanes == cut.count {
            let goal = centres[known] + f.evidence.right - at
            if abs(goal) < Self.trust {
                isInDrawnLane = true
                keptShift = (shift ?? 0, known, cut.count, f.stamp)
                nearLane = nil
                crossed = 0
                return .shift(goal)
            }
        }
        let isSettling = known != nil && chooser.wanted != nil
        isInDrawnLane = isSettling
        return .shift(besideLane(centres, at: at, f, from: isSettling ? shift : nil))
    }

    /// The comma can't tell the lane, as on a road wider than it can see across. The camera still says where in its lane the car is, so it goes to that place in the nearest lane, and never onto a line.
    /// It stays with that lane. A lane change moves both GPS and the camera's answer, so the car goes over with it. Only when GPS fits another lane clearly better, for two seconds, does it move without one.
    private func besideLane(_ centres: [Double], at: Double, _ f: ADASFrame, from start: Double?) -> Double {
        let goals = centres.map { $0 + f.evidence.right - at }
        // What the comma has seen beside us counts too, unless it fits no lane of this road.
        let scores = LaneChooser.scores(LaneRoad(sameWay: centres.count, total: centres.count, oneWay: true), f.evidence).map(\.value), top = scores.max() ?? 0
        let costs = zip(goals, scores).map { $0 * $0 / 8 + (top > LaneChooser.contradiction ? min(3, top - $1) : 0) }
        guard let best = costs.indices.min(by: { costs[$0] < costs[$1] }) else { return 0 }
        let last = nearLane?.shift ?? start ?? goals[best], near = goals.indices.min { abs(goals[$0] - last) < abs(goals[$1] - last) } ?? best
        var stay = near
        if crossed != 0, let from = nearLane, from.count == goals.count { stay = min(goals.count - 1, max(0, from.index + crossed)) } // over the line, whatever GPS says
        crossed = 0
        let dt = ADASMath.clamp(f.stamp - (nearLane?.time ?? f.stamp), 0, 0.5), isChanging = abs(f.evidence.right) > 1 // GPS comes over a little late
        let worse = costs[stay] - costs[best] > 1 && !isChanging ? (nearLane?.worse ?? 0) + dt : 0
        let isOver = worse >= 2, goal = goals[isOver ? best : stay]
        nearLane = (goal, isOver ? 0 : worse, f.stamp, isOver ? best : stay, goals.count)
        return abs(goal) < Self.trust ? goal : ADASMath.clamp(ADASMath.clamp(at, centres.min() ?? at, centres.max() ?? at) - at, -Self.trust, Self.trust) // at least inside our lanes
    }

    // MARK: Frames

    /// Moves everything to `now`. Call it once for every frame that is drawn.
    func step(to now: Double) {
        let dt = time.map { ADASMath.clamp(now - $0, 0, 0.1) } ?? 0
        time = now
        usePhoneAlone(at: now)
        guard let f = frame else { move(nil, at: now, dt); return }
        age = max(0, now - f.stamp - lag)
        move(f, at: now, dt)
        func share(_ a: Double) -> Double { 1 - pow(1 - a, dt * 60) }
        let sideways = share(tuning.sideShare), along = share(tuning.distanceShare)
        opacity = ADASMath.clamp(opacity + (age > tuning.hold ? -dt / tuning.fade : dt / 0.15), 0, 1)

        // What is ahead stays put on the ground. Bring it into the car's frame at this moment: the car has driven on and turned since the camera frame.
        let late = min(age, 0.5), driven = f.speed * late
        let turned = driven == 0 ? 0 : f.yaw != nil ? filter.turnRate * late : -(ADASMath.cubic(ADASFrame.pathX, f.path, driven + 0.5) - ADASMath.cubic(ADASFrame.pathX, f.path, driven)) / 0.5
        let sidestep = driven == 0 ? 0 : f.yaw != nil ? turned * driven / 2 : -ADASMath.cubic(ADASFrame.pathX, f.path, driven)
        func here(_ xs: [Double], _ ys: [Double]) -> [Double] { xs.map { ADASMath.at(xs, ys, $0 + driven) + sidestep + turned * $0 } }
        let path = here(ADASFrame.pathX, f.path), left = here(ADASFrame.laneX, f.leftLine), right = here(ADASFrame.laneX, f.rightLine)
        let isEngaged: Double = !f.engaged ? 0 : f.driverSteers ? 0.3 : 1
        let isSteering: Double = f.engaged && f.steering && !f.driverSteers ? 1 : 0, isBlinking: Double = f.leftBlinker || f.rightBlinker ? 1 : 0
        var s = smoothed ?? Smoothed(path: path, leftLine: left, rightLine: right, leftProbability: f.leftProbability, rightProbability: f.rightProbability,
                                     reach: f.reach, speed: f.speed, engaged: isEngaged, steering: isSteering, blinker: 0)

        // While the car turns, the smoothing must not drag the old points round with it.
        if let pose {
            let turn = drawnHeading.map { ADASMath.turn($0, pose.h) } ?? 0
            drawnHeading = pose.h
            if turn != 0, abs(turn) < 0.2 {
                func turned(_ ys: [Double], _ xs: [Double]) -> [Double] { zip(ys, xs).map { $0 + turn * $1 } }
                s.path = turned(s.path, ADASFrame.pathX)
                s.leftLine = turned(s.leftLine, ADASFrame.laneX)
                s.rightLine = turned(s.rightLine, ADASFrame.laneX)
                for i in cars.indices { cars[i].car.left += turn * (cars[i].car.distance + Self.bumper) }
            }
        }
        func ease(_ a: [Double], _ b: [Double]) -> [Double] { zip(a, b).map { ADASMath.lerp($0, $1, sideways) } }
        s.path = ease(s.path, path)
        // A jump means that the model renumbered its lines, as it does halfway through a lane change. Start the line again rather than slide it across the lane.
        if abs(s.leftLine[0] - left[0]) > tuning.laneJump { s.leftLine = left; s.leftOpacity = 0 } else { s.leftLine = ease(s.leftLine, left) }
        if abs(s.rightLine[0] - right[0]) > tuning.laneJump { s.rightLine = right; s.rightOpacity = 0 } else { s.rightLine = ease(s.rightLine, right) }
        s.leftProbability = ADASMath.lerp(s.leftProbability, f.leftProbability, share(0.12))
        s.rightProbability = ADASMath.lerp(s.rightProbability, f.rightProbability, share(0.12))
        s.isLeftShown = f.hasLanes && s.leftProbability >= (s.isLeftShown ? tuning.hideLaneBelow : tuning.showLaneAbove)
        s.isRightShown = f.hasLanes && s.rightProbability >= (s.isRightShown ? tuning.hideLaneBelow : tuning.showLaneAbove)
        s.leftOpacity = ADASMath.lerp(s.leftOpacity, s.isLeftShown ? s.leftProbability : 0, share(0.14))
        s.rightOpacity = ADASMath.lerp(s.rightOpacity, s.isRightShown ? s.rightProbability : 0, share(0.14))
        s.reach = ADASMath.lerp(s.reach, max(0, f.reach - driven), share(0.12))
        s.speed = ADASMath.lerp(s.speed, f.speed, share(0.2))
        s.engaged = ADASMath.lerp(s.engaged, isEngaged, share(0.15))
        s.steering = ADASMath.lerp(s.steering, isSteering, share(0.15))
        s.blinker = ADASMath.lerp(s.blinker, isBlinking, share(0.15))
        mapDrawsLanes = ADASMath.lerp(mapDrawsLanes, areLanesOnMap && cut != nil && laneDetail?.isHere == true ? 1 : 0, share(0.08))
        follow(f, late: late, turned: turned, speed: s.speed, sideways: sideways, along: along, at: now, dt)
        s.cars = cars.map(\.car)
        smoothed = s
    }

    /// With no packets, the phone's own fixes keep the position going, at its own speed and with no turn rate.
    private func usePhoneAlone(at now: Double) {
        guard let phone, phone.time != phoneUsed, arrived.map({ now - $0 > 1.5 }) ?? true, now - phone.time <= 3 else { return }
        phoneUsed = phone.time
        anchorPlane(phone.latitude, phone.longitude)
        use(.phone)
        filter.take(at: phone.time - lag, fix: plane!.point(latitude: phone.latitude, longitude: phone.longitude), heading: phone.heading ?? filter.h, speed: max(0, phone.speed), yaw: nil)
    }

    /// The display position: one place and bearing for the camera, the car and the overlay.
    private func move(_ f: ADASFrame?, at now: Double, _ dt: Double) {
        guard let filterTime = filter.time else { return }
        func share(_ time: Double) -> Double { 1 - exp(-dt / time) }
        let late = max(0, now - lag - filterTime), next = filter.ahead(min(late, 1.5)), isFirst = shift == nil
        var p = pose ?? next
        if hypot(next.x - p.x, next.y - p.y) > 30 { p = next }
        if late < 1.5 {
            p.h += filter.turnRate * dt
            let swing = filter.turnRate * tuning.pose.arm
            p.x += (sin(p.h) * filter.speed + cos(p.h) * swing) * dt
            p.y += (cos(p.h) * filter.speed - sin(p.h) * swing) * dt
        }
        let hide = share(hypot(next.x - p.x, next.y - p.y) > 1 ? 0.4 : tuning.pose.hideStep) // the small step each packet brings
        p.h += ADASMath.turn(p.h, next.h) * hide
        p.x += (next.x - p.x) * hide
        p.y += (next.y - p.y) * hide
        pose = p

        var goal = 0.0, isDrawn = false
        if let f, age < 10 {
            let on = roadLine?.snap(p)
            switch drawnLaneGoal(p, f) {
            case .shift(let value): goal = value; isDrawn = true
            case .none:
                if let choice { goal = on.map { choice.offset - $0.right } ?? error?.value ?? 0 }
                else {
                    switch guess {
                    case .within(let low, let high): goal = on.map { ADASMath.clamp(ADASMath.clamp($0.right, low, high) - $0.right, -Self.trust, Self.trust) } ?? 0
                    case .shift(let value): goal = value
                    case nil: goal = 0
                    }
                }
            }
        }
        // The shift belongs to the ground, not to the car. Round a corner, sideways becomes along the road, and that part fades after it.
        let isCorner = filter.isInCorner, turn = shiftHeading.map { ADASMath.turn($0, p.h) } ?? 0, sideways = shift ?? 0, ahead = forward
        shiftHeading = p.h
        if shift != nil { shift = sideways * cos(turn) - ahead * sin(turn) }
        forward = sideways * sin(turn) + ahead * cos(turn)
        if !isCorner { forward -= ADASMath.clamp(forward * share(1), -1.5 * dt, 1.5 * dt) }
        // A lane found late slides in at 1.5 m/s at most, and a lost one lets go more slowly.
        var rate = choice != nil || guess != nil || cut != nil ? 1.5 : 0.7
        if let cut {
            let me = cut.offset(of: p.point) + (shift ?? 0)
            if me < cut.left + 0.9 || me > cut.right - 0.9 { rate = 3 }
        }
        // In a corner neither road's lane applies, until Mapbox's lines for the new road are there.
        let isSettled = !isCorner || (isDrawn && (f?.stamp ?? 0) - turnedAt < 8)
        let want = isSettled ? goal : shift ?? goal
        if let now = shift, !isFirst, smoothed != nil { shift = now + ADASMath.clamp((want - now) * share(tuning.pose.shiftEase), -rate * dt, rate * dt) }
        else { shift = want }
        shownTurn += (laneTurn - shownTurn) * share(0.4)
    }

    /// Where to draw the car now.
    var drawn: DrivePose? {
        guard let p = pose else { return nil }
        guard tuning.anchor == .lane else { return p }
        let right = shift ?? 0
        return DrivePose(x: p.x + cos(p.h) * right + sin(p.h) * forward, y: p.y - sin(p.h) * right + cos(p.h) * forward, h: p.h + shownTurn)
    }

    // MARK: Cars

    /// One marker per car. Track ids are hints, not identities: as a car merges, the lead's id can change several times in half a second.
    private func follow(_ f: ADASFrame, late: Double, turned: Double, speed ours: Double, sideways: Double, along: Double, at now: Double, _ dt: Double) {
        for i in cars.indices { cars[i].car.isSeen = false }
        var done: Set<UInt8> = []
        for track in f.tracks {
            let distance = track.distance + track.speed * late, left = track.left + turned * (distance + Self.bumper)
            let hasID = track.id != ADASFrame.Track.noID, isLead = track.kind != .nearby
            if hasID, done.contains(track.id) { continue }
            var found = hasID ? cars.firstIndex { $0.key == Int(track.id) } : nil
            if found.map({ abs(cars[$0].car.distance - distance) > 6 }) ?? true {
                if let other = cars.firstIndex(where: { !$0.car.isSeen && abs($0.car.distance - distance) < 3.2 && abs($0.car.left - left) < 1.3 }) {
                    if let old = found, old != other { cars[old].key = -1 }
                    found = other
                } else if let old = found { cars[old].key = -1; found = nil } // the id went to another car
            }
            if cars.contains(where: { $0.car.isSeen && abs($0.car.distance - distance) < 2.5 && abs($0.car.left - left) < 1.2 }) { continue }
            if hasID { done.insert(track.id) }
            let index: Int
            if let found { index = found } else {
                nextMarker += 1
                cars.append((-1, Car(distance: distance, left: left, speed: track.speed, lead: isLead ? 1 : 0, marker: nextMarker)))
                index = cars.count - 1
            }
            cars[index].key = hasID ? Int(track.id) : -1
            var car = cars[index].car
            car.isSeen = true
            car.distance = ADASMath.lerp(car.distance, distance, along)
            car.left = ADASMath.lerp(car.left, left, sideways)
            car.speed = ADASMath.lerp(car.speed, track.speed, 1 - pow(0.9, dt * 60))
            car.lead = ADASMath.lerp(car.lead, isLead ? 1 : 0, 1 - pow(0.93, dt * 60))
            car.isParked = abs(car.speed + ours) < 1.2
            // Radar measures along its own beam, so a car that stands far off to the side seems to roll away from us.
            let own = track.speed + f.speed, isAhead = abs(car.left) < 0.7 * (car.distance + Self.bumper)
            car.face(drives: own < -2.5 ? true : own > 2.5 && isAhead ? false : nil, dt)
            if !isLead, car.isParked, ours > 1.5, car.distance < 40 { curb.append((now, -car.left, track.id)) }
            car.warning = ADASMath.lerp(car.warning, isLead && age <= tuning.warnHold ? Self.warning(car, speed: ours) : 0, 1 - pow(0.85, dt * 60))
            cars[index].car = car
        }
        while let first = curb.first, first.time < now - 6 { curb.removeFirst() }
        noteLanes(f, ours: ours, at: now, dt)
        for i in cars.indices { cars[i].car.opacity = cars[i].car.isSeen ? min(1, cars[i].car.opacity + dt / 0.2) : cars[i].car.opacity - dt / 0.3 }
        cars.removeAll { $0.car.opacity <= 0 && !$0.car.isSeen }
    }

    /// Lanes that other cars use. Cross traffic passes through each lane too quickly to count.
    private func noteLanes(_ f: ADASFrame, ours: Double, at now: Double, _ dt: Double) {
        let steps = steps(f)
        if let usedSteps, usedSteps != steps {
            let moved = Int(Int8(truncatingIfNeeded: steps - usedSteps))
            usedLanes = abs(moved) > 2 ? [:] : Dictionary(uniqueKeysWithValues: usedLanes.map { ($0.key - moved, $0.value) })
        }
        usedSteps = steps
        let width = f.evidence.width > 0 ? f.evidence.width : 3.5
        var seen: Set<Int> = []
        for (_, car) in cars where car.isSeen && car.distance < 55 {
            let speed = car.speed + ours
            guard speed > 1.5 || (ours < 1.5 && abs(speed) < 1.2) else { continue }
            let path = ADASMath.at(ADASFrame.pathX, f.path, min(74, car.distance + Self.bumper + 2.4)), lane = Int(((path - car.left) / width).rounded())
            guard lane != 0, abs(lane) <= 3 else { continue }
            var used = usedLanes[lane] ?? (0, now, 0)
            if seen.insert(lane).inserted { used.seconds = min(2, used.seconds + dt) }
            used.last = now
            used.far = max(used.far - 4 * dt, car.distance + 6)
            usedLanes[lane] = used
        }
        usedLanes = usedLanes.filter { now - $0.value.last < ($0.value.seconds < 0.8 ? 0.4 : 5) }
    }

    /// Time to contact alone isn't enough: an ordinary stop at a light would turn the lead red. So the braking needed to stop closing 2 m short counts too.
    static func warning(_ car: Car, speed ours: Double) -> Double {
        guard car.speed < -1 else { return 0 }
        let contact = car.distance / -car.speed, braking = car.speed * car.speed / 2 / max(0.5, car.distance - 2)
        if contact < 3, braking > 2 { return 2 }
        return contact < 5.5 && (braking > 0.8 || (ours > 5 && car.distance / ours < 0.8)) ? 1 : 0
    }
}
