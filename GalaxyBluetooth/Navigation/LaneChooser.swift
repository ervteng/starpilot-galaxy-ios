import Foundation

/// The lanes of the road the car is on.
struct LaneRoad: Equatable {
    /// Lanes in our direction.
    let sameWay: Int
    /// Lanes on the whole road.
    let total: Int
    let oneWay: Bool
    /// An odd total with no split given can have the extra lane on either side. This is the other possible count for our direction.
    var otherSameWay: Int?

    /// The most that a bare count is believed for. Lanes that Mapbox draws are there to see, so they have no limit.
    static let most = 6

    /// The comma's map: a total for the road, and sometimes a count for our direction.
    static func comma(total: Int, sameWay: Int, oneWay: Bool) -> LaneRoad? {
        let lanes = sameWay > 0 ? sameWay : oneWay ? total : total / 2
        if sameWay == 0, !oneWay, total % 2 == 1, total > 1, lanes < most { return LaneRoad(sameWay: lanes, total: total, oneWay: false, otherSameWay: lanes + 1) }
        return (1...most).contains(lanes) ? LaneRoad(sameWay: lanes, total: max(lanes, total), oneWay: oneWay) : nil
    }

    /// Mapbox counts only our direction. The rest comes from the comma's map if that is larger, else it is assumed to match.
    static func mapbox(sameWay: Int, comma: LaneRoad?) -> LaneRoad? {
        guard (1...most).contains(sameWay) else { return nil }
        if comma?.oneWay == true { return LaneRoad(sameWay: sameWay, total: sameWay, oneWay: true) }
        return LaneRoad(sameWay: sameWay, total: comma.map { !$0.oneWay && $0.total > sameWay ? $0.total : 2 * sameWay } ?? 2 * sameWay, oneWay: false)
    }

    /// Lanes that Mapbox draws beside the car.
    static func drawn(sameWay: Int, comma: LaneRoad?) -> LaneRoad {
        if let comma, !comma.oneWay, comma.total > sameWay { return LaneRoad(sameWay: sameWay, total: comma.total, oneWay: false) }
        return LaneRoad(sameWay: sameWay, total: sameWay, oneWay: true)
    }
}

/// Picks the lane from the comma's evidence and a lane count, Mapbox's first. Section 5.2 of the plan has the rules.
struct LaneChooser {
    enum Source: String { case mapbox = "Mapbox", comma = "Comma" }
    struct Choice: Equatable {
        /// Counted from 0 at the side of oncoming traffic, or nil while a new count is being settled.
        let lane: Int?
        let lanes: Int
        /// How far right of the mapped road line the car should be.
        let offset: Double
        let source: Source
    }
    typealias Score = (value: Double, lanes: Int, lane: Int)

    static let holdWithoutCount = 3.0
    static let newCountLasts = 1.0
    static let stuckFor = 5.0
    /// Evidence that says this much against every lane doesn't fit the road, as on a freeway wider than the comma can see across. Then it can't pick a lane.
    static let contradiction = -3.0

    private(set) var road: LaneRoad?
    /// A different count that hasn't lasted long enough to be believed.
    private(set) var wanted: LaneRoad?
    private(set) var source = Source.comma
    private(set) var lanes = 0
    /// Goes up at every turn onto another road.
    private(set) var corners = 0
    private var time: Double?
    private var wantedSince = 0.0
    private var withoutCount = 0.0
    private var lane: Int?
    private var waited = 0.0
    private var steps = 0
    private var offset: Double?
    private var stuck = 0.0
    private var behind = 0
    private var doubtUntil = -Double.infinity

    /// Every lane of every possible split, higher is better.
    /// The comma scores up to five lanes to a side, and Mapbox draws roads that are wider. More than five then counts as five: whatever speaks
    /// against five speaks against six too, and near either edge of the road the other side still settles the lane.
    static func scores(_ road: LaneRoad, _ evidence: ADASFrame.LaneEvidence) -> [Score] {
        func score(_ side: [Double], _ lanes: Int) -> Double { lanes < side.count ? side[lanes] : side.last ?? 0 }
        return [road.sameWay, road.otherSameWay].compactMap { $0 }.flatMap { lanes in
            (0..<max(0, lanes)).map { (score(evidence.lanesLeft, $0) + score(evidence.lanesRight, lanes - 1 - $0), lanes, $0) }
        }
    }
    private static func best(_ road: LaneRoad, _ evidence: ADASFrame.LaneEvidence) -> Double { scores(road, evidence).map(\.value).max() ?? 0 }

    private mutating func forget() {
        road = nil; lane = nil; offset = nil; wanted = nil
    }

    /// beside: the lane the car is already drawn in, from Mapbox's own lane lines.
    /// steps: lanes crossed so far, when that is more than the comma counted.
    mutating func update(at now: Double, evidence: ADASFrame.LaneEvidence, steps counted: Int? = nil, mapbox given: LaneRoad?, comma: LaneRoad?, side: Double, beside: Int? = nil) -> Choice? {
        let dt = time.map { min(0.5, now - $0) } ?? 0
        let all = counted ?? evidence.steps, jump = ((all - steps + 128) & 255) - 128
        let isMissed = all != evidence.steps && (evidence.steps - all) & 255 != behind // the comma's scores are still those of the lane before
        behind = (evidence.steps - all) & 255
        if isMissed { doubtUntil = now + 5 }
        let corner = abs(jump) >= 32, moved = corner ? 0 : jump
        time = now
        steps = all
        if corner { corners += 1; forget(); waited = 0; stuck = 0; withoutCount = 0 }
        guard evidence.width > 0 else { return nil }
        var mapbox = given
        if let count = mapbox, let comma, Self.best(count, evidence) < Self.contradiction, Self.best(comma, evidence) > -1 { mapbox = nil } // radar rules out every lane in Mapbox's count
        if let current = lane, moved != 0 { lane = min(lanes - 1, max(0, current + moved)) }
        let from: Source = mapbox == nil ? .comma : .mapbox
        if let next = mapbox ?? comma {
            withoutCount = 0
            if next == road { source = from; wanted = nil }
            else if road == nil { take(next, from, evidence, beside) }
            else if next != wanted { wanted = next; wantedSince = now }
            else if now - wantedSince >= (beside != nil ? 0.4 : Self.newCountLasts) { take(next, from, evidence, beside) }
        } else {
            withoutCount += dt
            if withoutCount > Self.holdWithoutCount { forget() }
        }
        guard let road else { return nil }

        let scores = Self.scores(road, evidence), top = scores.map(\.value).max() ?? 0
        let odds = scores.map { exp($0.value - top) }, sum = odds.reduce(0, +)
        let winner = odds.firstIndex(of: odds.max() ?? 0) ?? 0
        waited = (scores[winner].lane != lane || scores[winner].lanes != lanes) && odds[winner] / sum > 0.93 && top > Self.contradiction && now >= doubtUntil ? waited + dt : 0
        if waited >= (lane == nil ? 0.5 : 1.5) || (scores.count == 1 && lane == nil) { lanes = scores[winner].lanes; lane = scores[winner].lane; waited = 0 }
        if let lane {
            stuck = 0
            let right = side * (Double(road.total) / 2 - Double(lanes) + Double(lane) + 0.5) * evidence.width + evidence.right
            offset = right
            return Choice(lane: lane, lanes: lanes, offset: right, source: source)
        }
        stuck += dt
        if stuck > Self.stuckFor { offset = nil }
        return offset.map { Choice(lane: nil, lanes: road.sameWay, offset: $0, source: source) }
    }

    /// Another count. The lane stays only if it exists there and the evidence still likes it.
    private mutating func take(_ next: LaneRoad, _ from: Source, _ evidence: ADASFrame.LaneEvidence, _ beside: Int?) {
        let all = Self.scores(next, evidence), top = all.map(\.value).max() ?? 0
        if let beside, lane != nil, all.contains(where: { $0.lanes == next.sameWay && $0.lane == beside && $0.value > top - 3 }) { lanes = next.sameWay; lane = beside; waited = 0 }
        let kept = all.first { $0.lanes == lanes && $0.lane == lane }
        if road != nil, !(kept.map { $0.value > top - 1 } ?? false) { lane = nil; waited = 0 }
        road = next; source = from; wanted = nil
    }
}

/// Which side of the mapped line the car is on, when the map gives only a distance, as on a one-way road.
/// It follows both possibilities and believes the one whose GPS error stays small and steady.
struct RoadSide {
    private struct Story { let sign: Double; var error: Double?; var cost = 0.0 }
    private var time: Double?
    private var stories = [Story(sign: 1), Story(sign: -1)]
    private var chosen: Int?

    /// The distance with its side, or nil when it's too close to call.
    mutating func pick(at now: Double, offset: Double, distance: Double) -> Double? {
        let dt = time.map { min(0.5, max(0, now - $0)) } ?? 0.05
        time = now
        if distance < 0.6, stories[0].error != nil {
            for (from, to) in [(0, 1), (1, 0)] where stories[to].cost + 1 < stories[from].cost {
                stories[from].cost = stories[to].cost + 1
                stories[from].error = offset - stories[from].sign * distance
            }
        }
        for index in stories.indices {
            let error = offset - stories[index].sign * distance, old = stories[index].error ?? error, move = error - old
            stories[index].cost = stories[index].cost * exp(-dt / 20) + dt * (min(4, move * move * 6) + (error / 2) * (error / 2) * 0.75 + (abs(error) > 4 ? 2 : 0))
            stories[index].error = old + move * min(1, dt / 3)
        }
        let best = stories[0].cost <= stories[1].cost ? 0 : 1, other = 1 - best
        if chosen == nil || (best != chosen && stories[chosen!].cost - stories[best].cost > 0.5) { chosen = best }
        return stories[other].cost - stories[best].cost > 0.5 || distance < 0.6 ? stories[chosen!].sign * distance : nil
    }
}
