import Foundation

/// A level shape, in metres. On the ground, or `height` metres above it.
struct ADASShape: Equatable {
    enum Kind: String { case road, mark, path, pathEdge = "edge", lane, shade, halo, guide }
    let kind: Kind
    /// Closed by whoever draws it.
    let ring: [ADASPoint]
    var opacity = 1.0
    /// 0 to 1 each. The road and its marks take the map's own colour instead.
    var color: ADASColor?
    var height: Double?
    /// Counts up from the bottom among ovals that share a middle.
    var nest = 0

    /// What lies on what, for shapes that are lifted: the path, its edges and the lane lines, then the ovals.
    var tier: Int { switch kind { case .shade, .halo: 2 + nest; case .pathEdge, .lane: 1; default: 0 } }
    static let tiers = 6
}

struct ADASColor: Equatable {
    var red, green, blue: Double
    init(_ red: Double, _ green: Double, _ blue: Double) { self.red = red; self.green = green; self.blue = blue }
    /// "#RRGGBB"
    init?(hex: String) {
        guard hex.count == 7, hex.hasPrefix("#"), let value = Int(hex.dropFirst(), radix: 16) else { return nil }
        self.init(Double(value >> 16) / 255, Double(value >> 8 & 255) / 255, Double(value & 255) / 255)
    }
    func mixed(_ other: ADASColor, _ share: Double) -> ADASColor {
        ADASColor(ADASMath.lerp(red, other.red, share), ADASMath.lerp(green, other.green, share), ADASMath.lerp(blue, other.blue, share))
    }
    var css: String {
        func byte(_ value: Double) -> Int { Int((ADASMath.clamp(value, 0, 1) * 255).rounded()) }
        return "rgb(\(byte(red)), \(byte(green)), \(byte(blue)))"
    }
}

/// The road the car is on, at its real width.
///
/// Mapbox draws ordinary roads about a third as wide as they are, so a car in the right place would sit beside its road. This is painted over it.
/// It has two parts. One follows the mapped line and is as wide as the lanes that are known. The other follows the car's own track and path: its lane,
/// and the lanes beside it that other cars are using now. That one covers street corners, ramps and turn lanes the map doesn't have.
struct ADASRoadSurface: Equatable {
    struct Cut: Equatable {
        let offset: Double; let isSolid: Bool
        /// openpilot's own line is drawn here ahead of the car, so this one isn't.
        var isSeen = false
    }
    /// How far a surface reaches to either side of its line, in metres.
    struct Reach: Equatable {
        var left, right: Double
        /// How far ahead of the car the lanes beside ours are known to go.
        var farLeft = 0.0, farRight = 0.0
    }
    static let edge = 0.6
    let line: [ADASPoint]
    let sides: Reach
    /// Extra room for a row of parked cars, on the outer side.
    let parking: Double
    let side: Double
    let ownLine: [ADASPoint]
    let ownHalf: Double
    /// The lanes beside our own, on top of ownHalf.
    let beside: Reach
    /// Where the car is along ownLine.
    let ownAt: Double
    let cuts: [Cut]
    let junctions: [ADASPoint]
    /// Which of Mapbox's lines this follows, or 0 for the car's own track.
    let lineID: Int
    /// Another number means another road.
    let corner: Int

    init?(_ now: ADASTelemetry) {
        guard let f = now.frame, let p = now.pose else { return nil }
        let isLane = now.tuning.anchor == .lane
        let width = f.evidence.width > 0 ? f.evidence.width : 3.5, road = now.chooser.road
        let shift = isLane ? now.shift ?? 0 : 0, forward = isLane ? now.forward : 0, on = now.roadLine?.snap(p)
        let xs = ADASFrame.pathX, reach = max(4, f.reach), past = xs.firstIndex { $0 > reach }
        let top = past.map { max(1, $0 - 1) } ?? xs.count - 1, slope = reach < 10 ? 0 : (f.path[top] - f.path[top - 1]) / (xs[top] - xs[top - 1])

        /// A line beside the car's own track and path, `off` metres to the right of where GPS has the car.
        func track(_ off: Double, wholeTrail: Bool, far: Double = 75) -> (behind: [ADASPoint], ahead: [ADASPoint]) {
            let behind = now.trail.filter { (wholeTrail || $0.corner == now.corner) && $0.pose.point.distance(to: p.point) > 2 }.map { $0.pose.place(ahead: 0, left: -off) }
            // Just started: the road doesn't begin under the car.
            return (behind.isEmpty ? [p.place(ahead: -12, left: -off)] : behind, [0, 6, 12, 20, 30, 40, 50, 60, 75].filter { $0 <= far }.map { x in
                p.place(ahead: x + forward, left: (x <= xs[top] ? ADASMath.at(xs, f.path, x) : f.path[top] + (x - xs[top]) * slope) - off)
            })
        }
        corner = now.corner
        side = f.side
        let right: Double
        if let on, let roadLine = now.roadLine {
            line = roadLine.painted(behind: now.trail.filter { $0.corner == now.corner }.map(\.pose.point))
            right = on.right + shift
            junctions = roadLine.junctions
            lineID = roadLine.id
        } else {
            right = now.sinceMapped > 10 ? 0 : now.nearLine.map { $0 + shift } ?? 0
            let own = track(shift - right, wholeTrail: false)
            line = own.behind + own.ahead
            junctions = []
            lineID = 0
        }
        // The middle of our lane, from the lane lines that openpilot sees. The paint follows it, so that the two sets of lines agree.
        let seen = f.evidence.width > 0, centre = right - (seen && isLane ? f.evidence.right : 0)
        let total = road?.total ?? 0, full = Double(total) * width / 2
        // In a corner the car is on its way to this road, not on it. Far to the side it is on another one.
        let isOn = !now.filter.isInCorner && abs(centre) < (total > 0 ? full + 1.5 * width : 8)
        var sides = Reach(left: ADASRoadPainter.mapboxHalfWidth, right: ADASRoadPainter.mapboxHalfWidth), grid = 0.0
        if total > 0 {
            if isOn, seen {
                let first = total % 2 == 0 ? width / 2 : 0
                grid = centre - first - ((centre - first) / width).rounded() * width
            }
            sides = Reach(left: full - grid, right: full + grid)
        }
        if isOn {
            sides.left = max(sides.left, width / 2 - centre)
            sides.right = max(sides.right, width / 2 + centre)
        }
        self.sides = Reach(left: min(14, sides.left + Self.edge), right: min(14, sides.right + Self.edge))
        var cuts: [Cut] = []
        if let road, total > 1, isOn {
            let ours = now.choice?.lane == nil ? 0 : now.chooser.lanes, middle = f.side * (Double(total - ours) - Double(total) / 2) * width + grid
            var off = grid - Double(total) * width / 2 - 2 * width
            while off < sides.right - 0.5 {
                let isSeen = seen && ((now.smoothed?.isLeftShown == true && abs(off - centre + width / 2) < 0.3) || (now.smoothed?.isRightShown == true && abs(off - centre - width / 2) < 0.3))
                if off > 0.5 - sides.left { cuts.append(Cut(offset: off, isSolid: !road.oneWay && ours > 0 && abs(off - middle) < 0.1, isSeen: isSeen)) }
                off += width
            }
        }
        self.cuts = cuts

        // Cars standing beside the outer lane while we drive past are parked, so the road is wider than its lanes there.
        var rows: [UInt8: [Double]] = [:]
        let outerEdge = f.side > 0 ? self.sides.right : self.sides.left
        for car in now.curb {
            let off = (right + car.right) * f.side
            if off > outerEdge, off < outerEdge + 2.6 { rows[car.id, default: []].append(off) }
        }
        let outer = rows.values.filter { $0.count > 8 }.compactMap { $0.max() }
        parking = outer.count > 1 ? (outer.max() ?? outerEdge) + 1.1 - outerEdge : 0

        let lanes = now.lanesBeside
        beside = Reach(left: Double(lanes.left) * width, right: Double(lanes.right) * width, farLeft: lanes.farLeft, farRight: lanes.farRight)
        let own = track(shift, wholeTrail: true, far: max(12, min(lineID == 0 ? 40 : 60, max(f.reach + 14, lanes.farLeft + 20, lanes.farRight + 20))))
        ownLine = own.behind + own.ahead
        ownAt = zip(ownLine.prefix(own.behind.count + 1), ownLine.prefix(own.behind.count + 1).dropFirst()).reduce(0) { $0 + $1.0.distance(to: $1.1) }
        ownHalf = width / 2 + Self.edge
    }
}

/// Turns the surface into shapes, and keeps the roads just left painted. The road is fixed to the ground, so new shapes are needed only when something changes.
struct ADASRoadPainter {
    static let mapboxHalfWidth = 2.4
    /// Where the paint ends it is this narrow, so the end lies hidden on Mapbox's own road.
    private static let tip = 0.8
    private var sides: ADASRoadSurface.Reach?
    private var beside = ADASRoadSurface.Reach(left: 0, right: 0)
    private var corner = 0
    private var signature = ""
    private var last: (line: Int, shape: ADASShape, place: ADASPoint)?
    private var old: [(shape: ADASShape, place: ADASPoint)] = []
    private var rings: [[ADASPoint]] = []

    mutating func reset() { self = ADASRoadPainter() }

    /// Whether the paint covers a place.
    func covers(_ p: ADASPoint) -> Bool {
        rings.contains { ring in
            var isInside = false, j = ring.count - 1
            for i in ring.indices {
                if (ring[i].y > p.y) != (ring[j].y > p.y), p.x < (ring[j].x - ring[i].x) * (p.y - ring[i].y) / (ring[j].y - ring[i].y) + ring[i].x { isInside.toggle() }
                j = i
            }
            return isInside
        }
    }

    /// A line in steps of 2.5 m, with the distance along it and the direction to its right at every step.
    private struct Track {
        var points: [ADASPoint] = [], along: [Double] = [0], right: [ADASPoint] = [], most: [(left: Double, right: Double)] = []
        init(_ line: [ADASPoint]) {
            for (a, b) in zip(line, line.dropFirst()) {
                let steps = max(1, Int((a.distance(to: b) / 2.5).rounded()))
                for k in 0..<steps { points.append(ADASPoint(x: a.x + (b.x - a.x) * Double(k) / Double(steps), y: a.y + (b.y - a.y) * Double(k) / Double(steps))) }
            }
            if let end = line.last { points.append(end) }
            for (a, b) in zip(points, points.dropFirst()) { along.append(along[along.count - 1] + a.distance(to: b)) }
            right = points.indices.map { i in
                let a = points[max(0, i - 2)], b = points[min(points.count - 1, i + 2)], length = max(a.distance(to: b), 0.001)
                return ADASPoint(x: (b.y - a.y) / length, y: -(b.x - a.x) / length)
            }
            // Inside a tight bend the edge must not pass the bend's own middle, or the shape folds over itself.
            most = points.indices.map { i in
                let a = max(0, i - 3), b = min(points.count - 1, i + 3), length = along[b] - along[a]
                let turn = atan2(right[a].x * right[b].y - right[a].y * right[b].x, right[a].x * right[b].x + right[a].y * right[b].y) // positive to the left
                let radius = abs(turn) < 0.02 ? .infinity : 0.8 * length / abs(turn)
                return turn > 0 ? (radius, .infinity) : (.infinity, radius)
            }
        }
        var length: Double { along.last ?? 0 }
        func at(_ i: Int, _ off: Double) -> ADASPoint {
            let off = ADASMath.clamp(off, -most[i].left, most[i].right)
            return ADASPoint(x: points[i].x + right[i].x * off, y: points[i].y + right[i].y * off)
        }
        func strip(_ range: ClosedRange<Int>, _ left: (Double) -> Double, _ right: (Double) -> Double) -> [ADASPoint] {
            range.map { at($0, right(along[$0])) } + range.reversed().map { at($0, left(along[$0])) }
        }
    }

    /// New shapes, or nil when the last ones still hold. dt eases a change of width over about a second.
    mutating func paint(_ surface: ADASRoadSurface?, at place: ADASPoint, dt: Double) -> [ADASShape]? {
        guard let surface, surface.line.count > 1 else {
            guard !signature.isEmpty else { return nil }
            reset()
            return []
        }
        func ease(_ value: Double) -> Double { let u = ADASMath.clamp(value, 0, 1); return u * u * (3 - 2 * u) }
        func toward(_ now: Double, _ next: Double) -> Double { now + ADASMath.clamp(next - now, -3.6 * dt, 3.6 * dt) }
        // Another road starts at its own width. The width of the last one says nothing about it.
        if let now = sides, corner == surface.corner { sides = .init(left: toward(now.left, surface.sides.left), right: toward(now.right, surface.sides.right)) } else { sides = surface.sides }
        beside = .init(left: toward(beside.left, surface.beside.left), right: toward(beside.right, surface.beside.right),
                       farLeft: surface.beside.left > 0 ? surface.beside.farLeft : beside.farLeft, farRight: surface.beside.right > 0 ? surface.beside.farRight : beside.farRight)
        corner = surface.corner
        let sides = sides ?? surface.sides, beside = beside
        func short(_ value: Double) -> String { String(Int((value * 10).rounded())) }
        let next = [String(surface.lineID), short(sides.left), short(sides.right), short(surface.parking), short(beside.left), short(beside.right), "\(Int(place.x.rounded())),\(Int(place.y.rounded()))"]
            .joined(separator: "|") + surface.cuts.map { short($0.offset) + ($0.isSolid ? "s" : "") + ($0.isSeen ? "o" : "") }.joined(separator: ",")
        guard next != signature else { return nil }
        signature = next

        let track = Track(surface.line), end = track.length, final = track.points.count - 1, isMapped = surface.lineID != 0
        guard final > 1 else { return nil }
        // On Mapbox's line it narrows until it lies inside Mapbox's own road, which carries on from there. With no line there is nothing to carry on, so it fades out.
        func narrowed(_ wide: Double, _ along: Double) -> Double {
            isMapped ? Self.tip + (max(Self.tip, wide) - Self.tip) * ease((end - along) / 18) * ease(along / 15) : wide
        }
        let right = { narrowed(sides.right + (surface.side > 0 ? surface.parking : 0), $0) }, left = { -narrowed(sides.left + (surface.side > 0 ? 0 : surface.parking), $0) }
        func fade(_ i: Int) -> Double { isMapped ? 1 : ease((end - track.along[i]) / 25) }
        var last = final
        while last > 0, fade(last) < 0.999 { last -= 1 }

        var shapes: [ADASShape] = []
        let solid = ADASShape(kind: .road, ring: track.strip(0...max(1, last), left, right))
        shapes.append(solid)
        for i in max(1, last)..<max(final, 1) { shapes.append(ADASShape(kind: .road, ring: track.strip(i...(i + 1), left, right), opacity: (fade(i) + fade(i + 1)) / 2)) }
        let own = Track(surface.ownLine)
        if own.points.count > 1 {
            func reach(_ along: Double, _ lanes: Double, _ far: Double) -> Double {
                let ahead = along - surface.ownAt, wide = surface.ownHalf + lanes * ease((far + 24 - ahead) / 24) * ease((ahead + 35) / 14)
                return Self.tip + (wide - Self.tip) * ease((own.length - along) / 18)
            }
            shapes.append(ADASShape(kind: .road, ring: own.strip(0...(own.points.count - 1), { -reach($0, beside.left, beside.farLeft) }, { reach($0, beside.right, beside.farRight) })))
        }
        rings = shapes.filter { $0.opacity > 0.5 }.map(\.ring) + old.map(\.shape.ring)
        let here = track.points.indices.min { track.points[$0].distance(to: place) < track.points[$1].distance(to: place) }.map { track.along[$0] } ?? 0
        for cut in surface.cuts {
            var step = 0
            for i in 0..<final {
                step += 1
                let room = cut.offset > 0 ? narrowed(sides.right, track.along[i]) : narrowed(sides.left, track.along[i])
                if cut.isSeen, track.along[i] > here - 2, track.along[i] < here + 65 { continue }
                if (!cut.isSolid && step % 4 != 0) || fade(i) < 0.6 || abs(cut.offset) + 1 > room || surface.junctions.contains(where: { $0.distance(to: track.points[i]) < 9 }) { continue }
                let thin = cut.isSolid ? 0.09 : 0.07
                shapes.append(ADASShape(kind: .mark, ring: track.strip(i...(i + 1), { _ in cut.offset - thin }, { _ in cut.offset + thin })))
            }
        }
        if let before = self.last, before.line != surface.lineID, before.line != 0 { old = Array(([(before.shape, before.place)] + old).prefix(2)) }
        old.removeAll { $0.place.distance(to: place) > 80 }
        self.last = (surface.lineID, solid, place)
        return old.map(\.shape) + shapes
    }
}
