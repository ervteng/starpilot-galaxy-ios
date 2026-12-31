import Foundation

/// Where the camera is, for shapes on a slope. Mapbox can only lift a shape as a whole, so a slope is a row of level pieces.
/// Seen from behind, a piece that is a little higher than the one before it would leave a gap to it, and a lower one would cover its end.
/// So each corner moves along the line of sight, from where it is on the slope to the height of its piece. From the camera it then looks the same as on the slope.
struct ADASEye {
    let place: ADASPoint
    /// Metres above the ground.
    let height: Double

    func corner(_ p: ADASPoint, at height: Double, on level: Double) -> ADASPoint {
        guard self.height - max(height, level) > 1 else { return p }
        let share = (self.height - level) / (self.height - height)
        return ADASPoint(x: place.x + (p.x - place.x) * share, y: place.y + (p.y - place.y) * share)
    }
}

/// The path, lane lines and cars of one moment as shapes on the ground, from the smoothed values in ADASTelemetry. No map types, so it can be tested.
struct ADASOverlayGeometry {
    struct CarMark: Equatable {
        let id: Int
        let place: ADASPoint
        /// Radians, clockwise from north.
        let heading: Double
        /// A little smaller while a car appears or goes. Mapbox can't fade one car model of several.
        let size: Double
        let color: ADASColor
        /// How much of that colour covers the model's own, 0 to 1. Little enough that windows and lights still show.
        let tint: Double
        /// Metres to the lead, for its label. Nil while a road above hides the lead. The map draws labels over everything, so the number would seem to belong to the car beside it.
        let distance: Double?
        /// Metres above the ground, on a raised road.
        var height = 0.0
    }
    /// On a raised road, or where `stands` asks for it, each has a height, and a slope is a row of small level steps.
    private(set) var shapes: [ADASShape] = []
    private let lift: ADASLift
    /// Shapes on a flat road get a height too, just above it. The map paints flat shapes over everything, also over a bridge that crosses above. Only lifted ones go behind it.
    private let stands: Bool
    private let eye: ADASEye
    /// The highest step on a slope, in metres. Half of it has to be less than any of the heights below, or the upper end of a piece lies in the road.
    static let rise = 0.08
    /// Just above the road, so that nothing is hidden in it, and what lies on top a little higher.
    private static func above(_ kind: ADASShape.Kind) -> Double { switch kind { case .shade: 0.08; case .halo: 0.11; case .pathEdge: 0.18; default: 0.14 } }
    private(set) var cars: [CarMark] = []
    /// Our own car shows its brake lights. No other car ever does, because nothing says when they brake.
    private(set) var brakeLights = false

    static let cyan = ADASColor(0.10, 0.86, 1), green = ADASColor(0.16, 1, 0.52), pale = ADASColor(0.55, 0.85, 0.95), gray = ADASColor(0.62, 0.65, 0.72)
    static let amber = ADASColor(1, 0.68, 0.10), red = ADASColor(1, 0.20, 0.17), white = ADASColor(1, 1, 1)
    private static let nose = 1.7
    private static let carHalfLength = 2.4

    /// How many metres one screen point covers on the ground, straight ahead of the car.
    struct Scale {
        let perPoint: Double
        /// Metres from the camera to the car, and how the ground tilts away.
        let camera, tilt: Double

        init(latitude: Double, zoom: Double, pitch: Double, height: Double) {
            perPoint = 78271.517 * cos(latitude * .pi / 180) / pow(2, zoom)
            camera = max(1, 1.5 * height * perPoint)
            tilt = sin(pitch * .pi / 180)
        }
        func eye(behind pose: DrivePose, on ground: Double) -> ADASEye {
            ADASEye(place: pose.place(ahead: -camera * tilt, left: 0), height: ground + camera * max(0, 1 - tilt * tilt).squareRoot())
        }
        func at(_ ahead: Double) -> Double { perPoint * ADASMath.clamp((camera + ahead * tilt) / camera, 0.3, 40) }
    }

    /// `roads` where the map draws raised roads, which can hide what is under them.
    init(_ now: ADASTelemetry, scale: Scale, lift: ADASLift = ADASLift(), stands: Bool = false, roads: LaneDetail? = nil) {
        self.lift = lift
        self.stands = stands || lift.isRaised
        eye = scale.eye(behind: now.drawn ?? DrivePose(x: 0, y: 0, h: 0), on: lift.ground)
        guard let s = now.smoothed, let pose = now.drawn, now.opacity > 0.01 else { return }
        path(s, pose, now, scale)
        lane(s.leftLine, s.leftOpacity * (1 - now.mapDrawsLanes) * now.opacity, pose, scale)
        lane(s.rightLine, s.rightOpacity * (1 - now.mapDrawsLanes) * now.opacity, pose, scale)
        if now.brakeLights {
            brakeLights = true
            glow(behind: pose, now.opacity)
        }
        for car in s.cars { add(car, s, pose, now.opacity, roads) }
    }

    /// One piece. `x` is how far ahead of the car each end is.
    private mutating func add(_ kind: ADASShape.Kind, _ a: (ADASPoint, ADASPoint), _ b: (ADASPoint, ADASPoint), x: (Double, Double), opacity: Double, color: ADASColor, nest: Int = 0) {
        guard stands else { return shapes.append(ADASShape(kind: kind, ring: Self.quad(a, b), opacity: opacity, color: color)) }
        func between(_ p: ADASPoint, _ q: ADASPoint, _ u: Double) -> ADASPoint { ADASPoint(x: ADASMath.lerp(p.x, q.x, u), y: ADASMath.lerp(p.y, q.y, u)) }
        let steps = Self.steps(lift.at(x.1) - lift.at(x.0))
        for i in 0..<steps {
            let u = Double(i) / Double(steps), v = Double(i + 1) / Double(steps), above = Self.above(kind), level = lift.at(ADASMath.lerp(x.0, x.1, (u + v) / 2)) + above
            func rim(_ u: Double) -> (ADASPoint, ADASPoint) {
                let height = lift.at(ADASMath.lerp(x.0, x.1, u)) + (lift.isRaised ? above : 0) // on a flat road it looks the same as painted on the ground
                return (eye.corner(between(a.0, b.0, u), at: height, on: level), eye.corner(between(a.1, b.1, u), at: height, on: level))
            }
            shapes.append(ADASShape(kind: kind, ring: Self.quad(rim(u), rim(v)), opacity: opacity, color: color, height: level, nest: nest))
        }
    }
    static func steps(_ climb: Double, rise: Double = rise) -> Int { min(15, max(1, Int((abs(climb) / rise).rounded(.up)))) }

    /// An oval on the ground, `long` and `wide` metres from its middle.
    private mutating func oval(_ kind: ADASShape.Kind, at place: DrivePose, x: Double, long: Double, wide: Double, opacity: Double, color: ADASColor, nest: Int = 0) {
        guard lift.isRaised else {
            let ground = lift.at(x), level = ground + Self.above(kind)
            let ring = (0..<16).map { i -> ADASPoint in
                let a = Double(i) * .pi / 8, p = place.place(ahead: cos(a) * long, left: sin(a) * wide)
                return stands ? eye.corner(p, at: ground, on: level) : p
            }
            return shapes.append(ADASShape(kind: kind, ring: ring, opacity: opacity, color: color, height: stands ? level : nil, nest: nest))
        }
        // Cut across into slices, each level.
        func rim(_ i: Int) -> (ADASPoint, ADASPoint) { let a = Double(i) * .pi / 8; return (place.place(ahead: -cos(a) * long, left: sin(a) * wide), place.place(ahead: -cos(a) * long, left: -sin(a) * wide)) }
        for i in 0..<8 { add(kind, rim(i), rim(i + 1), x: (x - cos(Double(i) * .pi / 8) * long, x - cos(Double(i + 1) * .pi / 8) * long), opacity: opacity, color: color, nest: nest) }
    }

    /// Four corners between two steps along a line.
    private static func quad(_ a: (ADASPoint, ADASPoint), _ b: (ADASPoint, ADASPoint)) -> [ADASPoint] { [a.0, b.0, b.1, a.1] }

    /// It shows what openpilot plans, not where the car will go, so it is never bent or clipped to fit the road.
    private mutating func path(_ s: ADASTelemetry.Smoothed, _ pose: DrivePose, _ now: ADASTelemetry, _ scale: Scale) {
        let reach = min(75, s.reach), shown = now.opacity * ADASMath.clamp((reach - 2.5) / 3, 0, 1), length = max(0.5, reach - Self.nose), steps = 20
        guard shown > 0.01 else { return }
        func color(_ steering: ADASColor) -> ADASColor { Self.gray.mixed(Self.pale, s.engaged).mixed(steering, s.steering).mixed(Self.amber, s.blinker) }
        let near = color(Self.cyan), far = color(Self.green)
        func y(_ x: Double) -> Double { ADASMath.cubic(ADASFrame.pathX, s.path, x) }
        typealias Rim = (outer: (ADASPoint, ADASPoint), left: (ADASPoint, ADASPoint), right: (ADASPoint, ADASPoint))
        func rim(_ u: Double) -> Rim {
            let x = Self.nose + length * u, slope = y(x + 0.5) - y(x - 0.5), n = hypot(1, slope), point = scale.at(x)
            let half = max(now.tuning.pathWidth / 2 * (1 - now.tuning.pathTaper * u), point * 1.1), edge = max(0.09, point * 0.55)
            func side(_ off: Double) -> ADASPoint { pose.place(ahead: x - slope / n * off, left: y(x) + off / n) }
            return ((side(half), side(-half)), (side(half), side(half - edge)), (side(edge - half), side(-half)))
        }
        var last = rim(0)
        for i in 1...steps {
            let u = Double(i) / Double(steps), middle = u - 0.5 / Double(steps), next = rim(u)
            let tip = min(1, (1 - middle) / 0.28), tint = near.mixed(far, middle)
            let x = (Self.nose + length * Double(i - 1) / Double(steps), Self.nose + length * u)
            add(.path, last.outer, next.outer, x: x, opacity: shown * tip * 0.62 * ADASMath.lerp(1, 0.72, middle), color: tint)
            for (a, b) in [(last.left, next.left), (last.right, next.right)] { add(.pathEdge, a, b, x: x, opacity: shown * tip * 0.95, color: tint.mixed(Self.white, 0.35)) }
            last = next
        }
    }

    private mutating func lane(_ line: [Double], _ opacity: Double, _ pose: DrivePose, _ scale: Scale) {
        guard opacity > 0.01 else { return }
        let steps = 14
        func rim(_ u: Double) -> (ADASPoint, ADASPoint) {
            let x = 65 * u, y = ADASMath.cubic(ADASFrame.laneX, line, x), half = max(0.075, scale.at(x) * 0.85)
            return (pose.place(ahead: x, left: y + half), pose.place(ahead: x, left: y - half))
        }
        var last = rim(0)
        for i in 1...steps {
            let u = Double(i) / Double(steps), middle = u - 0.5 / Double(steps), next = rim(u)
            add(.lane, last, next, x: (65 * Double(i - 1) / Double(steps), 65 * u), opacity: opacity * min(1, (1 - middle) / 0.35, 0.25 + middle * 6) * 0.95, color: Self.white)
            last = next
        }
    }

    /// The faint red light on the road behind our car.
    private mutating func glow(behind pose: DrivePose, _ opacity: Double) {
        for (nest, (size, strength)) in [(1.0, 0.10), (0.75, 0.12), (0.5, 0.14)].enumerated() {
            let x = ADASCarBody.ownMiddle - Self.carHalfLength - 0.5, middle = pose.place(ahead: x, left: 0)
            oval(.halo, at: DrivePose(x: middle.x, y: middle.y, h: pose.h), x: x, long: 1.3 * size, wide: 1.5 * size, opacity: opacity * strength, color: Self.red, nest: nest)
        }
    }

    private mutating func add(_ car: ADASTelemetry.Car, _ s: ADASTelemetry.Smoothed, _ pose: DrivePose, _ opacity: Double, _ roads: LaneDetail?) {
        let ahead = car.distance + ADASTelemetry.bumper + Self.carHalfLength, place = pose.place(ahead: ahead, left: car.left)
        // Cars near our own path point along it, and one that comes the other way is turned around. Its lights are part of the model, so those that face us are white and never red.
        let x = min(ahead, 74), slope = ADASMath.cubic(ADASFrame.pathX, s.path, x + 0.5) - ADASMath.cubic(ADASFrame.pathX, s.path, x - 0.5)
        let along = pose.h - atan(ADASMath.clamp(slope, -0.5, 0.5)) * (abs(car.left) < 6 ? 1 : 0)
        let hot = ADASMath.clamp(car.warning, 0, 1), warn = Self.amber.mixed(Self.red, ADASMath.clamp(car.warning - 1, 0, 1))
        let calm = car.lead > 0.5 ? ADASColor(0.95, 0.96, 0.98) : ADASColor(0.80, 0.83, 0.89)
        // The car, its shadow and its label come and go together.
        let shown = max(0, opacity * car.opacity), size = 0.7 + 0.3 * shown
        guard shown > 0.25 else { return }
        // Its shadow follows the slope ahead of us, whichever way it faces.
        let turned = DrivePose(x: place.x, y: place.y, h: along)
        for (nest, (share, strength)) in [(1.0, 0.07), (0.88, 0.09), (0.76, 0.12)].enumerated() { // soft at its edge
            oval(.shade, at: turned, x: ahead, long: 2.95 * share * size, wide: 1.4 * share * size, opacity: shown * strength, color: ADASColor(0, 0, 0), nest: nest)
        }
        if car.lead > 0.02 {
            oval(.halo, at: turned, x: ahead, long: 3.6, wide: 2.1, opacity: shown * car.lead * (0.22 + 0.5 * hot), color: ADASColor(0.75, 0.82, 1).mixed(warn, hot), nest: 3)
        }
        cars.append(CarMark(id: car.marker, place: place, heading: along + (car.isOncoming ? .pi : 0), size: size, color: calm.mixed(warn, hot * 0.85),
                            tint: max(ADASMath.lerp(0.2, 0.05, car.lead), 0.65 * hot),
                            distance: car.lead > 0.5 && roads?.isHidden(place, z: lift.at(ahead) + 1.2, from: eye) != true ? car.distance : nil, height: lift.at(ahead)))
    }
}

/// The turn and trip cards in one column at the side of a phone's map. The column reaches down to the tab bar.
struct ADASCardColumn: Equatable {
    /// The middle of the free part of the map, from its left edge.
    let middle: CGFloat
    /// What is covered below, by the tab bar.
    let below: CGFloat
    private static let margin: CGFloat = 12

    init(column card: CGRect, map: CGRect) {
        let left = card.minX - map.minX, right = map.maxX - card.maxX // where text runs from the right, the cards are there
        middle = right >= left ? map.width - (right - Self.margin) / 2 : (left - Self.margin) / 2
        below = min(map.height, max(0, map.maxY - card.maxY - Self.margin))
    }
}

/// A plain car made of stacked shapes, for when no model can be shown. Each layer is a flat outline raised from one height to another.
enum ADASCarBody {
    struct Layer: Equatable { let ring: [ADASPoint]; let base, top: Double; let color: ADASColor }
    /// Where our own car's middle is, from the comma on its windscreen.
    static let ownMiddle = -0.9

    /// `rise` from 0 to 1 lets a car grow out of the road as it fades in, because raised shapes can't be transparent one by one.
    static func layers(at place: DrivePose, color: ADASColor, rise: Double = 1, brakes: Bool = false) -> [Layer] {
        let glass = color.mixed(ADASColor(0.05, 0.06, 0.09), 0.86), dark = color.mixed(ADASColor(0.05, 0.05, 0.07), 0.6)
        // front and back in metres from the middle, half width, heights
        let parts: [(front: Double, back: Double, half: Double, base: Double, top: Double, color: ADASColor)] = [
            (2.32, -2.30, 0.90, 0.16, 0.46, dark), (2.40, -2.38, 0.93, 0.46, 0.82, color), (1.10, -1.92, 0.80, 0.82, 1.18, glass), (0.55, -1.45, 0.70, 1.18, 1.43, color),
        ]
        let lamp = Layer(ring: [(-2.36, 0.8), (-2.36, -0.8), (-2.46, -0.8), (-2.46, 0.8)].map { place.place(ahead: $0.0, left: $0.1) }, base: 0.62 * rise, top: 0.78 * rise, color: ADASColor(1, 0.06, 0.03))
        return (brakes ? [lamp] : []) + parts.map { part in
            // cut corners make it read as a car and not as a box
            let front = min(0.5, part.half * 0.5), back = min(0.28, part.half * 0.3)
            let outline: [(Double, Double)] = [
                (part.front, part.half - front), (part.front - front, part.half), (part.back + back, part.half), (part.back, part.half - back),
                (part.back, back - part.half), (part.back + back, -part.half), (part.front - front, -part.half), (part.front, front - part.half),
            ]
            return Layer(ring: outline.map { place.place(ahead: $0.0, left: $0.1) }, base: part.base * rise, top: part.top * rise, color: part.color)
        }
    }
}
