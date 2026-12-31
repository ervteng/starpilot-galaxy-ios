import Foundation

/// Metres east (x) and north (y) of a nearby origin. The overlay does all its work in these.
struct ADASPoint: Equatable {
    var x: Double
    var y: Double
    static func + (a: ADASPoint, b: ADASPoint) -> ADASPoint { ADASPoint(x: a.x + b.x, y: a.y + b.y) }
    func distance(to other: ADASPoint) -> Double { hypot(x - other.x, y - other.y) }
}

struct ADASPlane: Equatable {
    let latitude, longitude: Double
    let perLatitude, perLongitude: Double

    init(latitude: Double, longitude: Double) {
        self.latitude = latitude
        self.longitude = longitude
        let angle = latitude * .pi / 180
        perLatitude = 110574 + 1120 * pow(sin(angle), 2)
        perLongitude = 111320 * max(0.01, cos(angle))
    }
    func point(latitude: Double, longitude: Double) -> ADASPoint {
        ADASPoint(x: (longitude - self.longitude) * perLongitude, y: (latitude - self.latitude) * perLatitude)
    }
    func coordinate(_ point: ADASPoint) -> (latitude: Double, longitude: Double) {
        (latitude + point.y / perLatitude, longitude + point.x / perLongitude)
    }
}

/// Position, and bearing in radians clockwise from north.
struct DrivePose: Equatable {
    var x: Double
    var y: Double
    var h: Double
    var point: ADASPoint { ADASPoint(x: x, y: y) }
    /// The place `ahead` metres on and `left` metres to the left.
    func place(ahead: Double, left: Double) -> ADASPoint {
        ADASPoint(x: x + sin(h) * ahead - cos(h) * left, y: y + cos(h) * ahead + sin(h) * left)
    }
}

enum ADASMath {
    static func lerp(_ a: Double, _ b: Double, _ t: Double) -> Double { a + (b - a) * t }
    static func clamp(_ value: Double, _ low: Double, _ high: Double) -> Double { min(high, max(low, value)) }
    /// The shortest turn from one bearing to another.
    static func turn(_ from: Double, _ to: Double) -> Double { atan2(sin(to - from), cos(to - from)) }
    /// Straight lines between the points, and the end values past them.
    static func at(_ xs: [Double], _ ys: [Double], _ x: Double) -> Double {
        if x <= xs[0] { return ys[0] }
        for i in 1..<xs.count where x <= xs[i] { return lerp(ys[i - 1], ys[i], (x - xs[i - 1]) / (xs[i] - xs[i - 1])) }
        return ys[ys.count - 1]
    }
    /// A smooth curve through the points, and straight on past them.
    static func cubic(_ xs: [Double], _ ys: [Double], _ x: Double) -> Double {
        let n = xs.count
        let first = (ys[1] - ys[0]) / (xs[1] - xs[0]), last = (ys[n - 1] - ys[n - 2]) / (xs[n - 1] - xs[n - 2])
        if x <= xs[0] { return ys[0] + first * (x - xs[0]) }
        if x >= xs[n - 1] { return ys[n - 1] + last * (x - xs[n - 1]) }
        var i = 1
        while x > xs[i] { i += 1 }
        func slope(_ j: Int) -> Double { j <= 0 ? first : j >= n - 1 ? last : (ys[j + 1] - ys[j - 1]) / (xs[j + 1] - xs[j - 1]) }
        let h = xs[i] - xs[i - 1], t = (x - xs[i - 1]) / h
        let a = t * t * (3 - 2 * t), b = t * (1 - t) * (1 - t) * h, c = t * t * (t - 1) * h
        return ys[i - 1] * (1 - a) + ys[i] * a + slope(i - 1) * b + slope(i) * c
    }
}

/// The car's position and bearing, steadied over the last few seconds.
///
/// Speed and turn rate carry it from packet to packet, and GPS pulls it back slowly, so GPS jitter doesn't reach the screen.
/// It remembers only its own place and bearing, so an old bad fix fades out. Stopped, it holds still.
struct PoseFilter {
    struct Tuning: Equatable {
        /// Seconds GPS takes to correct the bearing, and the position.
        var bearingTime = 2.0
        var positionTime = 3.0
        /// A jump of more than this many metres has to last this many seconds.
        var jump = 3.0
        var jumpLasts = 1.0
        /// Seconds to average the shift into the lane, and to ease it.
        var shiftAverage = 0.7
        var shiftEase = 0.4
        /// Seconds to hide the small step each packet brings.
        var hideStep = 0.12
        /// Metres from the back axle to the comma, which swings sideways in a turn.
        var arm = 1.8
        /// Radians a second. GPS bearing lags in a tighter turn than this, so there the turn rate alone counts.
        var bend = 0.1
        /// Seconds the bearing correction starts again with after such a turn.
        var afterBend = 0.3
    }

    var tuning: Tuning
    private(set) var time: Double?
    private(set) var x = 0.0
    private(set) var y = 0.0
    private(set) var h = 0.0
    private(set) var speed = 0.0
    private(set) var turnRate = 0.0
    /// The last fix was too far off to be believed yet.
    private(set) var isFixOff = false
    private var offFor = 0.0
    private var bearingOffFor = 0.0
    private var lastError = ADASPoint(x: 0, y: 0)
    private var bearingSeen = 0.0

    init(_ tuning: Tuning = Tuning()) { self.tuning = tuning }

    var pose: DrivePose { DrivePose(x: x, y: y, h: h) }
    /// Turning so tightly that this is a street corner and not a bend.
    var isInCorner: Bool { speed > 0.5 && abs(turnRate) * 45 > speed }

    func ahead(_ dt: Double) -> DrivePose {
        let middle = h + turnRate * dt / 2, swing = turnRate * tuning.arm
        return DrivePose(x: x + (sin(middle) * speed + cos(middle) * swing) * dt, y: y + (cos(middle) * speed - sin(middle) * swing) * dt, h: h + turnRate * dt)
    }

    /// Another clock or origin. Nothing in the world moved.
    mutating func shift(time offset: Double = 0, by move: ADASPoint = ADASPoint(x: 0, y: 0)) {
        time = time.map { $0 + offset }
        x += move.x
        y += move.y
    }

    mutating func take(at now: Double, fix: ADASPoint?, heading: Double, speed v: Double, yaw: Double?) {
        let dt = time.map { ADASMath.clamp(now - $0, 0, 2) } ?? 0, still = v < 0.3, first = time == nil
        time = now
        if first {
            h = heading
            if let fix { x = fix.x; y = fix.y }
        } else {
            let rate = still ? 0 : yaw ?? turnRate * 0.8
            var half = self
            half.speed = (speed + v) / 2
            half.turnRate = (turnRate + rate) / 2
            let next = half.ahead(dt)
            x = next.x; y = next.y; h = next.h
            turnRate = rate
        }
        speed = still ? 0 : v
        if yaw == nil { turnRate = 0 }
        guard let fix, !first else { return }

        if abs(turnRate) >= tuning.bend { bearingSeen = min(bearingSeen, tuning.afterBend) }
        if v > 2.5, abs(turnRate) < tuning.bend { // GPS heading means nothing at walking pace
            bearingSeen += dt
            let window = yaw == nil ? 0.3 : min(tuning.bearingTime, max(0.2, bearingSeen))
            let off = ADASMath.turn(h, heading - atan2(turnRate * tuning.arm, v))
            bearingOffFor = abs(off) > 0.35 ? bearingOffFor + dt : 0
            if bearingOffFor == 0 || bearingOffFor > tuning.jumpLasts { h += off * (1 - exp(-dt / window)) }
        }
        let error = ADASPoint(x: fix.x - x, y: fix.y - y), size = hypot(error.x, error.y)
        let same = error.distance(to: lastError) < 1.5
        lastError = error
        isFixOff = size > tuning.jump
        if isFixOff {
            offFor = same ? offFor + dt : 0
            if offFor < tuning.jumpLasts { return }
            if size > 30 { x = fix.x; y = fix.y; return }
        } else { offFor = 0 }
        if still, size < tuning.jump { return }
        let share = 1 - exp(-dt / tuning.positionTime)
        x += error.x * share
        y += error.y * share
    }
}
