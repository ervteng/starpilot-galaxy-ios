import Foundation

/// The path, lane lines and cars of one moment as shapes on the ground, from the smoothed values in ADASTelemetry. No map types, so it can be tested.
struct ADASOverlayGeometry {
    struct CarMark: Equatable {
        let id: Int
        let place: ADASPoint
        /// Radians, clockwise from north.
        let heading: Double
        /// From 0 as a car appears to 1.
        let size: Double
        let color: ADASColor
        /// How much of that colour covers the model's own, 0 to 1. Little enough that windows and lights still show.
        let tint: Double
        /// Metres to the lead, for its label.
        let distance: Double?
    }
    private(set) var shapes: [ADASShape] = []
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
        func at(_ ahead: Double) -> Double { perPoint * ADASMath.clamp((camera + ahead * tilt) / camera, 0.3, 40) }
    }

    init(_ now: ADASTelemetry, scale: Scale) {
        guard let s = now.smoothed, let pose = now.drawn, now.opacity > 0.01 else { return }
        path(s, pose, now, scale)
        lane(s.leftLine, s.leftOpacity * (1 - now.mapDrawsLanes) * now.opacity, pose, scale)
        lane(s.rightLine, s.rightOpacity * (1 - now.mapDrawsLanes) * now.opacity, pose, scale)
        if now.brakeLights {
            brakeLights = true
            glow(behind: pose, now.opacity)
        }
        for car in s.cars { add(car, s, pose, now.opacity) }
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
            shapes.append(ADASShape(kind: .path, ring: Self.quad(last.outer, next.outer), opacity: shown * tip * 0.62 * ADASMath.lerp(1, 0.72, middle), color: tint))
            for (a, b) in [(last.left, next.left), (last.right, next.right)] {
                shapes.append(ADASShape(kind: .pathEdge, ring: Self.quad(a, b), opacity: shown * tip * 0.95, color: tint.mixed(Self.white, 0.35)))
            }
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
            shapes.append(ADASShape(kind: .lane, ring: Self.quad(last, next), opacity: opacity * min(1, (1 - middle) / 0.35, 0.25 + middle * 6) * 0.95, color: Self.white))
            last = next
        }
    }

    /// The faint red light on the road behind our car.
    private mutating func glow(behind pose: DrivePose, _ opacity: Double) {
        for (size, strength) in [(1.0, 0.10), (0.75, 0.12), (0.5, 0.14)] {
            let ring = (0..<16).map { let a = Double($0) * .pi / 8; return pose.place(ahead: ADASCarBody.ownMiddle - Self.carHalfLength - 0.5 + cos(a) * 1.3 * size, left: sin(a) * 1.5 * size) }
            shapes.append(ADASShape(kind: .halo, ring: ring, opacity: opacity * strength, color: Self.red))
        }
    }

    private mutating func add(_ car: ADASTelemetry.Car, _ s: ADASTelemetry.Smoothed, _ pose: DrivePose, _ opacity: Double) {
        let ahead = car.distance + ADASTelemetry.bumper + Self.carHalfLength, place = pose.place(ahead: ahead, left: car.left)
        // Cars near our own path point along it.
        let x = min(ahead, 74), slope = ADASMath.cubic(ADASFrame.pathX, s.path, x + 0.5) - ADASMath.cubic(ADASFrame.pathX, s.path, x - 0.5)
        let heading = pose.h - atan(ADASMath.clamp(slope, -0.5, 0.5)) * (abs(car.left) < 6 ? 1 : 0)
        let hot = ADASMath.clamp(car.warning, 0, 1), warn = Self.amber.mixed(Self.red, ADASMath.clamp(car.warning - 1, 0, 1))
        let calm = car.lead > 0.5 ? ADASColor(0.90, 0.91, 0.94) : car.isParked ? ADASColor(0.36, 0.39, 0.47) : ADASColor(0.58, 0.62, 0.72)
        let ghost = ADASMath.lerp(car.isParked ? 0.5 : 0.82, 1, car.lead), shown = max(0, opacity * car.opacity * ghost)
        guard shown > 0.01 else { return }
        let turned = DrivePose(x: place.x, y: place.y, h: heading)
        func oval(_ long: Double, _ wide: Double) -> [ADASPoint] { (0..<16).map { let a = Double($0) * .pi / 8; return turned.place(ahead: cos(a) * long, left: sin(a) * wide) } }
        shapes.append(ADASShape(kind: .shade, ring: oval(2.8, 1.25), opacity: shown * 0.4, color: ADASColor(0, 0, 0)))
        if car.lead > 0.02 {
            shapes.append(ADASShape(kind: .halo, ring: oval(3.6, 2.1), opacity: shown * car.lead * (0.22 + 0.5 * hot), color: ADASColor(0.75, 0.82, 1).mixed(warn, hot)))
        }
        cars.append(CarMark(id: car.marker, place: place, heading: heading, size: max(0, opacity * car.opacity), color: calm.mixed(warn, hot * 0.85),
                            tint: max(ADASMath.lerp(car.isParked ? 0.5 : 0.3, 0.05, car.lead), 0.65 * hot),
                            distance: car.lead > 0.5 && opacity * car.opacity > 0.25 ? car.distance : nil))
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
