import Foundation

/// A flat shape on the ground, in metres.
struct ADASShape: Equatable {
    enum Kind: String { case road, mark, path, pathEdge = "edge", lane, shade, halo }
    let kind: Kind
    /// Closed by whoever draws it.
    let ring: [ADASPoint]
    var opacity = 1.0
    /// 0 to 1 each. The road and its marks take the map's own colour instead.
    var color: ADASColor?
}

/// The same thing for a raised road: a straight piece with a width, climbing from one height to another. Mapbox can lift lines, but not filled shapes.
struct ADASStrip: Equatable {
    let from, to: ADASPoint
    let width: Double
    let fromHeight, toHeight: Double
    var opacity = 1.0
    var color: ADASColor
    var isRound = false
}

struct ADASColor: Equatable {
    var red, green, blue: Double
    init(_ red: Double, _ green: Double, _ blue: Double) { self.red = red; self.green = green; self.blue = blue }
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
/// The width is the live lane count times the measured lane width. With no count it's just wide enough to reach the car's own lane.
struct ADASRoadSurface: Equatable {
    struct Cut: Equatable { let offset: Double; let isSolid: Bool }
    let line: [ADASPoint]
    let half: Double
    /// Extra room for a row of parked cars, on the outer side.
    let parking: Double
    let side: Double
    /// The car's own lane along its track and path, which covers street corners.
    let ownLine: [ADASPoint]
    let ownHalf: Double
    let cuts: [Cut]
    let junctions: [ADASPoint]
    /// Which of Mapbox's lines this follows, or 0 for the car's own track.
    let lineID: Int

    init?(_ now: ADASTelemetry) {
        guard let f = now.frame, let p = now.pose else { return nil }
        let isLane = now.tuning.anchor == .lane
        let width = f.evidence.width > 0 ? f.evidence.width : 3.5, road = now.chooser.road
        let shift = isLane ? now.shift ?? 0 : 0, forward = isLane ? now.forward : 0, on = now.roadLine?.snap(p)
        let xs = ADASFrame.pathX, reach = max(4, f.reach), past = xs.firstIndex { $0 > reach }
        let top = past.map { max(1, $0 - 1) } ?? xs.count - 1, slope = reach < 10 ? 0 : (f.path[top] - f.path[top - 1]) / (xs[top] - xs[top - 1])

        /// A line beside the car's own track and path, `off` metres to the right of where GPS has the car.
        func beside(_ off: Double, wholeTrail: Bool, far: Double = 75) -> [ADASPoint] {
            let behind = now.trail.filter { (wholeTrail || $0.corner == now.corner) && $0.pose.point.distance(to: p.point) > 2 }.map { $0.pose.place(ahead: 0, left: -off) }
            return behind + [0, 6, 12, 20, 30, 45, 60, 75].filter { $0 <= far }.map { x in
                p.place(ahead: x + forward, left: (x <= xs[top] ? ADASMath.at(xs, f.path, x) : f.path[top] + (x - xs[top]) * slope) - off)
            }
        }
        let right: Double
        if let on, let roadLine = now.roadLine {
            line = roadLine.painted
            right = on.right + shift
            junctions = roadLine.junctions
            lineID = roadLine.id
        } else {
            right = now.sinceMapped > 10 ? 0 : now.nearLine.map { $0 + shift } ?? 0
            line = beside(shift - right, wholeTrail: false)
            junctions = []
            lineID = 0
        }
        let full = road.map { Double($0.total) * width / 2 } ?? 0
        half = min(14, max(full, min(10, abs(right) + width / 2)) + 0.6)
        side = f.side
        var cuts: [Cut] = []
        if let road, road.total > 1, full + 0.1 >= abs(right) + width / 2 - 0.6 {
            let ours = now.choice?.lane == nil ? 0 : now.chooser.lanes
            for i in 1..<road.total { cuts.append(Cut(offset: f.side * (Double(i) - Double(road.total) / 2) * width, isSolid: !road.oneWay && ours > 0 && i == road.total - ours)) }
        }
        self.cuts = cuts

        // Cars standing beside the outer lane while we drive past are parked, so the road is wider than its lanes there.
        var rows: [UInt8: [Double]] = [:]
        for car in now.curb {
            let off = (right + car.right) * f.side
            if off > half, off < half + 2.6 { rows[car.id, default: []].append(off) }
        }
        let outer = rows.values.filter { $0.count > 8 }.compactMap { $0.max() }
        parking = outer.count > 1 ? (outer.max() ?? half) + 1.1 - half : 0
        ownLine = beside(shift, wholeTrail: true, far: max(12, min(75, f.reach)))
        ownHalf = width / 2 + 0.6
    }
}

/// Turns the surface into shapes, and keeps the roads just left painted. The road is fixed to the ground, so new shapes are needed only when something changes.
struct ADASRoadPainter {
    static let mapboxHalfWidth = 2.4
    private var half: Double?
    private var signature = ""
    private var last: (line: Int, shape: ADASShape)?
    private var old: [ADASShape] = []

    mutating func reset() { self = ADASRoadPainter() }

    /// A line in steps of 2.5 m, with the distance along it and the direction to its right at every step.
    private struct Track {
        var points: [ADASPoint] = [], along: [Double] = [0], right: [ADASPoint] = []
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
        }
        var length: Double { along.last ?? 0 }
        func at(_ i: Int, _ off: Double) -> ADASPoint { ADASPoint(x: points[i].x + right[i].x * off, y: points[i].y + right[i].y * off) }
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
        if let now = half, abs(surface.half - now) <= 12 { half = now + ADASMath.clamp(surface.half - now, -3.6 * dt, 3.6 * dt) } else { half = surface.half }
        let half = half ?? surface.half
        func short(_ value: Double) -> String { String(Int((value * 10).rounded())) }
        let next = [String(surface.lineID), short(half), short(surface.parking), "\(Int(place.x.rounded())),\(Int(place.y.rounded()))"]
            .joined(separator: "|") + surface.cuts.map { short($0.offset) + ($0.isSolid ? "s" : "") }.joined(separator: ",")
        guard next != signature else { return nil }
        signature = next

        let track = Track(surface.line), end = track.length, final = track.points.count - 1
        guard final > 1 else { return nil }
        func ease(_ value: Double) -> Double { let u = ADASMath.clamp(value, 0, 1); return u * u * (3 - 2 * u) }
        // It narrows to Mapbox's own width over the last 60 m, and fades out over the last 30 m ahead and 20 m behind.
        func width(_ along: Double, _ more: Double) -> Double {
            Self.mapboxHalfWidth + (max(Self.mapboxHalfWidth, half + more) - Self.mapboxHalfWidth) * ease((end - along) / 60) * ease(along / 25 + 0.3)
        }
        let right = { width($0, surface.side > 0 ? surface.parking : 0) }, left = { -width($0, surface.side > 0 ? 0 : surface.parking) }
        func fade(_ i: Int) -> Double { ease((end - track.along[i]) / 30) * ease(track.along[i] / 20) }
        var first = 0, last = final
        while first < final, fade(first) < 0.999 { first += 1 }
        while last > first, fade(last) < 0.999 { last -= 1 }

        var shapes: [ADASShape] = []
        let solid = ADASShape(kind: .road, ring: track.strip(first...max(first, last), left, right))
        if last > first { shapes.append(solid) }
        let own = Track(surface.ownLine)
        if own.points.count > 1 { shapes.append(ADASShape(kind: .road, ring: own.strip(0...(own.points.count - 1), { _ in -surface.ownHalf }, { _ in surface.ownHalf }))) }
        for i in Array(0..<first) + Array(max(first, last)..<final) { shapes.append(ADASShape(kind: .road, ring: track.strip(i...(i + 1), left, right), opacity: (fade(i) + fade(i + 1)) / 2)) }
        for cut in surface.cuts {
            var step = 0
            for i in 0..<final {
                step += 1
                if (!cut.isSolid && step % 4 != 0) || fade(i) < 0.6 || abs(cut.offset) + 1 > width(track.along[i], 0) || surface.junctions.contains(where: { $0.distance(to: track.points[i]) < 9 }) { continue }
                let thin = cut.isSolid ? 0.09 : 0.07
                shapes.append(ADASShape(kind: .mark, ring: track.strip(i...(i + 1), { _ in cut.offset - thin }, { _ in cut.offset + thin })))
            }
        }
        if let before = self.last, before.line != surface.lineID, before.line != 0 { old = Array(([before.shape] + old).prefix(2)) }
        self.last = (surface.lineID, solid)
        return old + shapes
    }
}
