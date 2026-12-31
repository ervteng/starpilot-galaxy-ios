import Foundation

/// A road's line as Mapbox draws it, with the lanes it gives before some intersections.
/// It lives in memory only. Mapbox's terms don't allow storing answers from its navigation services.
struct ADASRoadLine {
    struct Stop {
        let latitude, longitude: Double
        /// Lanes in our direction as they reach this intersection, or 0 when Mapbox lists none.
        let lanes: Int
        /// Other roads meet here.
        let isJunction: Bool
    }
    struct Place: Equatable {
        /// Metres along the line.
        let along: Double
        /// Metres to the right of it.
        let right: Double
    }
    private struct Mark { let along, from: Double; let lanes: Int }

    let id: Int
    let points: [ADASPoint]
    /// What to paint: from the start until the road turns a corner.
    private let painted: [ADASPoint]
    let junctions: [ADASPoint]
    var length: Double { along.last ?? 0 }
    private let along: [Double]
    private let marks: [Mark]

    init?(id: Int, coordinates: [(latitude: Double, longitude: Double)], stops: [Stop], plane: ADASPlane) {
        var points: [ADASPoint] = [], along: [Double] = []
        for c in coordinates {
            let p = plane.point(latitude: c.latitude, longitude: c.longitude)
            guard let last = points.last else { points.append(p); along.append(0); continue }
            let step = p.distance(to: last)
            if step > 0.01 { points.append(p); along.append(along[along.count - 1] + step) }
        }
        guard points.count > 1, let length = along.last, length > 1 else { return nil }
        self.id = id
        self.points = points
        self.along = along

        var marks: [Mark] = [], junctions: [ADASPoint] = [], from = 0.0
        for stop in stops {
            let at = plane.point(latitude: stop.latitude, longitude: stop.longitude)
            let nearest = points.indices.min { points[$0].distance(to: at) < points[$1].distance(to: at) } ?? 0
            if stop.lanes > 0 { marks.append(Mark(along: along[nearest], from: from, lanes: stop.lanes)) }
            if stop.isJunction { junctions.append(at) }
            from = along[nearest]
        }
        self.marks = marks
        self.junctions = junctions

        var end = points.count
        search: for i in points.indices.dropFirst().dropLast() {
            let bearing = atan2(points[i].x - points[i - 1].x, points[i].y - points[i - 1].y)
            var j = i
            while j < points.count - 1, along[j] - along[i] < 15 {
                if cos(atan2(points[j + 1].x - points[j].x, points[j + 1].y - points[j].y) - bearing) < 0.8 { end = j + 1; break search }
                j += 1
            }
        }
        painted = Array(points[..<end])
    }

    /// The line starts where the car was when we asked, so it is carried straight back, as far as the car itself came that way.
    func painted(behind trail: [ADASPoint]) -> [ADASPoint] {
        let first = points[0], step = along[1], ahead = ADASPoint(x: (points[1].x - first.x) / step, y: (points[1].y - first.y) / step)
        let back = trail.reduce(0.0) { back, p in
            let behind = (first.x - p.x) * ahead.x + (first.y - p.y) * ahead.y, aside = (p.x - first.x) * ahead.y - (p.y - first.y) * ahead.x
            return behind > back && behind < 60 && abs(aside) < 8 ? behind : back
        }
        return back < 1 ? painted : [ADASPoint(x: first.x - ahead.x * back, y: first.y - ahead.y * back)] + painted
    }

    /// The closest place on the line within 20 m that runs the car's way.
    func snap(_ pose: DrivePose) -> Place? {
        var best: (off: Double, place: Place)?
        for i in points.indices.dropFirst() {
            let a = points[i - 1], dx = points[i].x - a.x, dy = points[i].y - a.y, length = along[i] - along[i - 1]
            let u = ADASMath.clamp(((pose.x - a.x) * dx + (pose.y - a.y) * dy) / length / length, 0, 1)
            let off = hypot(pose.x - a.x - dx * u, pose.y - a.y - dy * u)
            if off < best?.off ?? 20, cos(pose.h - atan2(dx, dy)) > 0.7 {
                best = (off, Place(along: along[i - 1] + u * length, right: ((pose.x - a.x) * dy - (pose.y - a.y) * dx) / length))
            }
        }
        return best?.place
    }

    /// Mapbox's lane count holds only from the last intersection to the one that lists it, and at most the last 100 m.
    func lanes(at place: Place) -> Int {
        marks.first { place.along <= $0.along && place.along > max($0.from, $0.along - 100) }?.lanes ?? 0
    }
}

/// Where the display position gets Mapbox's road line and lane count from. It must only ever return what is already here.
protocol RoadLineSource: AnyObject {
    /// Called for every packet. The answer has to fit where the car is.
    func road(at now: Double, pose: DrivePose, speed: Double, plane: ADASPlane) -> (line: ADASRoadLine, lanes: Int)?
    func restart()
}

/// When to ask Mapbox about the road just ahead. It only decides. MapboxLanes.swift sends the request.
struct RoadAheadPolicy {
    struct Question: Equatable {
        let pose: DrivePose
        let time: Double
        /// How far on the road to ask about, in metres.
        let distance: Double
    }
    private(set) var asked: Question?
    private(set) var isAnswered = false

    mutating func restart() { asked = nil; isAnswered = false }

    /// A question worth sending now, or nil. onLine: the last answer still fits the car. left: metres of it that remain ahead.
    mutating func question(at now: Double, pose: DrivePose, speed: Double, onLine: Bool, left: Double) -> Question? {
        let distance = max(250, 20 * speed)
        if let asked {
            guard isAnswered || now - asked.time > 10 else { return nil }
            let far = asked.pose.point.distance(to: pose.point), turned = abs(ADASMath.turn(asked.pose.h, pose.h))
            let worthIt = turned > 0.6 || (onLine && left < asked.distance / 3) || (!onLine && now - asked.time > 5 && far > 15)
            guard worthIt, far > 5 else { return nil }
        }
        let next = Question(pose: pose, time: now, distance: distance)
        asked = next
        isAnswered = false
        return next
    }

    /// The answer is here. A line shorter than asked counts as all there is, so the next question waits until most of it is used.
    mutating func answered(length: Double? = nil) {
        isAnswered = true
        if let length, let asked, length < asked.distance { self.asked = Question(pose: asked.pose, time: asked.time, distance: length) }
    }

    /// The answer starts here and goes about where we asked, instead of around the block.
    static func isUsable(_ line: ADASRoadLine, length: Double, question: Question) -> Bool {
        line.snap(question.pose) != nil && length <= 1.6 * question.distance
    }
}

/// Keeps the use of Mapbox's paid services inside their free amounts. Counts are kept on the phone and start again each month.
struct RequestBudget {
    let store: UserDefaults
    let name: String
    let perHour, perMonth: Int
    private var recent: [Date] = []

    init(store: UserDefaults, name: String, perHour: Int, perMonth: Int) {
        self.store = store; self.name = name; self.perHour = perHour; self.perMonth = perMonth
    }
    private func month(_ date: Date) -> String {
        let parts = Calendar(identifier: .gregorian).dateComponents([.year, .month], from: date)
        return "\(parts.year ?? 0)-\(parts.month ?? 0)"
    }
    func usedThisMonth(at date: Date) -> Int { store.string(forKey: name + ".month") == month(date) ? store.integer(forKey: name + ".count") : 0 }

    /// Counts one use, or says no.
    mutating func spend(at date: Date) -> Bool {
        recent.removeAll { date.timeIntervalSince($0) > 3600 }
        let used = usedThisMonth(at: date)
        guard recent.count < perHour, used < perMonth else { return false }
        recent.append(date)
        store.set(month(date), forKey: name + ".month")
        store.set(used + 1, forKey: name + ".count")
        return true
    }
}

extension ADASRoadLine {
    /// Reads the first route of a Directions answer with `steps=true&geometries=geojson&overview=full`.
    static func directions(_ data: Data, id: Int, plane: ADASPlane) -> (line: ADASRoadLine, length: Double)? {
        struct Answer: Decodable {
            struct Route: Decodable { let distance: Double; let geometry: Geometry; let legs: [Leg] }
            struct Geometry: Decodable { let coordinates: [[Double]] }
            struct Leg: Decodable { let steps: [Step] }
            struct Step: Decodable { let intersections: [Intersection]? }
            struct Intersection: Decodable { let location: [Double]; let bearings: [Int]?; let lanes: [Lane]? }
            struct Lane: Decodable {}
            let routes: [Route]?
        }
        guard let route = (try? JSONDecoder().decode(Answer.self, from: data))?.routes?.first else { return nil }
        let stops = route.legs.flatMap(\.steps).flatMap { $0.intersections ?? [] }.compactMap { stop -> Stop? in
            guard stop.location.count == 2 else { return nil }
            return Stop(latitude: stop.location[1], longitude: stop.location[0], lanes: stop.lanes?.count ?? 0, isJunction: (stop.bearings?.count ?? 0) != 2)
        }
        let coordinates = route.geometry.coordinates.filter { $0.count >= 2 }.map { (latitude: $0[1], longitude: $0[0]) }
        return ADASRoadLine(id: id, coordinates: coordinates, stops: stops, plane: plane).map { ($0, route.distance) }
    }
}

extension ADASRoadLine {
    /// The part of a longer line around the car: 30 m behind it to `ahead` metres in front. Nil when the car isn't on the line.
    /// Stops give the index of the line's point where an intersection is.
    static func part(of coordinates: [(latitude: Double, longitude: Double)], stops: [(index: Int, lanes: Int, isJunction: Bool)], id: Int,
                     near pose: DrivePose, ahead: Double, plane: ADASPlane) -> ADASRoadLine? {
        let points = coordinates.map { plane.point(latitude: $0.latitude, longitude: $0.longitude) }
        var best: (off: Double, index: Int)?
        for i in points.indices.dropFirst() {
            let a = points[i - 1], dx = points[i].x - a.x, dy = points[i].y - a.y, square = dx * dx + dy * dy
            guard square > 0.0001 else { continue }
            let u = ADASMath.clamp(((pose.x - a.x) * dx + (pose.y - a.y) * dy) / square, 0, 1), off = hypot(pose.x - a.x - dx * u, pose.y - a.y - dy * u)
            if off < best?.off ?? 20, cos(pose.h - atan2(dx, dy)) > 0.7 { best = (off, i) }
        }
        guard let here = best?.index else { return nil }
        var first = here - 1, last = here
        while first > 0, points[first].distance(to: pose.point) < 30 { first -= 1 }
        var far = points[last].distance(to: pose.point)
        while last < points.count - 1, far < ahead { far += points[last].distance(to: points[last + 1]); last += 1 }
        return ADASRoadLine(id: id, coordinates: Array(coordinates[first...last]), stops: stops.filter { (first...last).contains($0.index) }.map {
            Stop(latitude: coordinates[$0.index].latitude, longitude: coordinates[$0.index].longitude, lanes: $0.lanes, isJunction: $0.isJunction)
        }, plane: plane)
    }
}

/// The road ahead from the Navigation SDK's road graph: pieces in driving order, each with its own lane count.
/// Unlike the lanes in a Directions answer, a count here holds along its whole piece.
struct ADASGraphRoad {
    struct Piece: Equatable {
        let id: UInt
        let coordinates: [Place]
        /// 0 when Mapbox doesn't know.
        let lanes: Int
        /// More than one road leaves its end.
        let forks: Bool
    }
    struct Place: Equatable { let latitude, longitude: Double }
    let line: ADASRoadLine
    private let ends: [(along: Double, lanes: Int)]

    init?(id: Int, pieces: [Piece], plane: ADASPlane) {
        var coordinates: [(latitude: Double, longitude: Double)] = [], ends: [(along: Double, lanes: Int)] = [], stops: [ADASRoadLine.Stop] = [], along = 0.0
        for piece in pieces {
            for place in piece.coordinates {
                if let last = coordinates.last {
                    let step = plane.point(latitude: last.latitude, longitude: last.longitude).distance(to: plane.point(latitude: place.latitude, longitude: place.longitude))
                    if step <= 0.01 { continue }
                    along += step
                }
                coordinates.append((place.latitude, place.longitude))
            }
            ends.append((along, piece.lanes))
            if piece.forks, let end = piece.coordinates.last { stops.append(.init(latitude: end.latitude, longitude: end.longitude, lanes: 0, isJunction: true)) }
        }
        guard let line = ADASRoadLine(id: id, coordinates: coordinates, stops: stops, plane: plane) else { return nil }
        self.line = line
        self.ends = ends
    }

    func lanes(at place: ADASRoadLine.Place) -> Int { ends.first { place.along <= $0.along }?.lanes ?? 0 }
}
