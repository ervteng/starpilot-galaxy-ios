import Foundation

/// The selected route beside the path: a pale band on the road, two metres wide, from just behind the car to a few hundred metres ahead.
///
/// The path is openpilot's and lies on top. The route starts under it, in the car's own lane, and eases over to where the router draws the road.
/// So the two read as one way on, until the road turns off and only the route goes round. On a raised road it climbs with it.
/// The router's line has corners where a car drives a bend, so the band is rounded there.
struct ADASRouteLine: Equatable {
    static let width = 2.2
    private static let step = 8.0, reach = 400.0, behind = 6.0
    /// The car's own place across the road fades out of the line over this distance.
    private static let easing = 120.0

    /// Every 8 m, and closer together in a bend.
    private(set) var points: [ADASPoint] = []
    /// Metres above the ground for each point, or nil on a flat road. With `stands` a flat one has them too, to go behind a bridge above it.
    private(set) var heights: [Double]?

    /// Nothing when the car isn't on the route. `height` finds a road's height close to a place whose height is known.
    init(_ route: ADASRoute, at pose: DrivePose, lift: ADASLift = ADASLift(), stands: Bool = false, height: (DrivePose, Double) -> Double? = { _, _ in nil }) {
        guard let place = route.snap(pose) else { return }
        let stands = stands || lift.isRaised
        let start = max(0, place.along - Self.behind), end = min(route.length, place.along + Self.reach), count = Int((end - start) / Self.step)
        guard count > 0 else { return }
        // How far right of the rounded line the car is. In a corner that isn't the same as right of the router's.
        let line = route.rounded(at: place.along), across = (pose.x - line.x) * cos(line.h) - (pose.y - line.y) * sin(line.h)
        func spot(_ along: Double) -> DrivePose {
            let there = route.rounded(at: along), u = ADASMath.clamp((along - place.along) / Self.easing, 0, 1), at = there.place(ahead: 0, left: -across * (1 - u * u * (3 - 2 * u)))
            return DrivePose(x: at.x, y: at.y, h: there.h)
        }
        var heights: [Double] = [], z = 0.0, last: DrivePose?
        for i in 0...count {
            let along = start + Double(i) * Self.step, ahead = along - place.along, there = spot(along)
            if stands {
                if ahead <= 75 { z = lift.at(ahead) } else { z = max(0, height(there, z) ?? z) }
            }
            let next = z + 0.05 // on the road and under the path
            if let last, abs(ADASMath.turn(last.h, there.h)) > 0.15 {
                for k in 1..<4 {
                    points.append(spot(along - Self.step * (1 - Double(k) / 4)).point)
                    if let before = heights.last { heights.append(before + (next - before) / Double(5 - k)) }
                }
            }
            points.append(there.point)
            if stands { heights.append(next) }
            last = there
        }
        if stands { self.heights = heights }
    }

    /// The band as small level steps, for a camera there.
    func pieces(from eye: ADASEye) -> [ADASShape] {
        guard let heights, points.count > 1 else { return [] }
        let sides = points.indices.map { i -> (ADASPoint, ADASPoint) in
            let a = points[max(0, i - 1)], b = points[min(points.count - 1, i + 1)], length = max(0.01, a.distance(to: b))
            let x = (b.y - a.y) / length * Self.width / 2, y = -(b.x - a.x) / length * Self.width / 2
            return (ADASPoint(x: points[i].x - x, y: points[i].y - y), ADASPoint(x: points[i].x + x, y: points[i].y + y))
        }
        var out: [ADASShape] = []
        for i in points.indices.dropLast() {
            let steps = ADASOverlayGeometry.steps(heights[i + 1] - heights[i], rise: 0.04) // it lies lower than the path, so its steps are smaller
            func at(_ u: Double) -> (ADASPoint, ADASPoint) {
                (ADASPoint(x: ADASMath.lerp(sides[i].0.x, sides[i + 1].0.x, u), y: ADASMath.lerp(sides[i].0.y, sides[i + 1].0.y, u)),
                 ADASPoint(x: ADASMath.lerp(sides[i].1.x, sides[i + 1].1.x, u), y: ADASMath.lerp(sides[i].1.y, sides[i + 1].1.y, u)))
            }
            for k in 0..<steps {
                let level = ADASMath.lerp(heights[i], heights[i + 1], (Double(k) + 0.5) / Double(steps))
                func rim(_ u: Double) -> (ADASPoint, ADASPoint) {
                    let side = at(u), height = ADASMath.lerp(heights[i], heights[i + 1], u)
                    return (eye.corner(side.0, at: height, on: level), eye.corner(side.1, at: height, on: level))
                }
                let a = rim(Double(k) / Double(steps)), b = rim(Double(k + 1) / Double(steps))
                out.append(ADASShape(kind: .guide, ring: [a.0, b.0, b.1, a.1], opacity: 0.6, height: level))
            }
        }
        return out
    }
}

/// The whole route in metres, prepared once.
struct ADASRoute {
    let points: [ADASPoint]
    private let along: [Double]
    var length: Double { along.last ?? 0 }

    init?(_ coordinates: [(latitude: Double, longitude: Double)], plane: ADASPlane) {
        var points: [ADASPoint] = [], along: [Double] = []
        for c in coordinates {
            let p = plane.point(latitude: c.latitude, longitude: c.longitude)
            guard let last = points.last else { points.append(p); along.append(0); continue }
            let step = p.distance(to: last)
            if step > 0.05 { points.append(p); along.append(along[along.count - 1] + step) }
        }
        guard points.count > 1 else { return nil }
        self.points = points
        self.along = along
    }

    /// The nearest place that runs the car's way. A loop crosses its own road, so the direction matters.
    func snap(_ pose: DrivePose) -> (along: Double, right: Double)? {
        var best = 30.0, found: (along: Double, right: Double)?
        for i in points.indices.dropFirst() {
            let a = points[i - 1], dx = points[i].x - a.x, dy = points[i].y - a.y, length = along[i] - along[i - 1]
            if abs(pose.x - a.x) > length + best, abs(pose.y - a.y) > length + best { continue }
            let u = ADASMath.clamp(((pose.x - a.x) * dx + (pose.y - a.y) * dy) / length / length, 0, 1)
            let off = hypot(pose.x - a.x - dx * u, pose.y - a.y - dy * u)
            if off < best, cos(pose.h - atan2(dx, dy)) > 0.5 {
                best = off
                found = (along[i - 1] + u * length, ((pose.x - a.x) * dy - (pose.y - a.y) * dx) / length)
            }
        }
        return found
    }

    /// The same with its corners rounded: the mean of the line from 10 m before a place to 10 m after it. A right angle becomes a bend as tight as a car's.
    func rounded(at distance: Double) -> DrivePose {
        func middle(_ distance: Double) -> ADASPoint {
            let half = min(10, max(0, distance), max(0, length - distance)), all = (-4...4).map { point(at: distance + half * Double($0) / 4) }
            // The two ends count half, as they do in the mean of a line.
            return ADASPoint(x: (all.map(\.x).reduce(0, +) - (all[0].x + all[8].x) / 2) / 8, y: (all.map(\.y).reduce(0, +) - (all[0].y + all[8].y) / 2) / 8)
        }
        let here = middle(distance), a = middle(max(0, distance - 2)), b = middle(min(length, distance + 2))
        return DrivePose(x: here.x, y: here.y, h: atan2(b.x - a.x, b.y - a.y))
    }

    private func point(at distance: Double) -> ADASPoint {
        let d = ADASMath.clamp(distance, 0, length)
        var low = 0, high = along.count - 1
        while high - low > 1 {
            let middle = (low + high) / 2
            if along[middle] <= d { low = middle } else { high = middle }
        }
        let u = (d - along[low]) / (along[high] - along[low])
        return ADASPoint(x: ADASMath.lerp(points[low].x, points[high].x, u), y: ADASMath.lerp(points[low].y, points[high].y, u))
    }
}
