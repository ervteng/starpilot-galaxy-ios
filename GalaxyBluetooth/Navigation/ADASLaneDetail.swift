import Foundation

// Mapbox's own lanes: the lane lines, road surfaces and heights that its Standard style draws where it has lane detail.
// MapboxLaneDetail.swift reads them from the map, and ADASLaneTiles.swift sorts them into tiles.
// The layer names and properties are not documented by Mapbox. Everything here can fail, and then the lane count takes over.

/// The row of lanes beside the car, cut straight across the road at one point. Offsets are metres to the right of that point.
struct LaneCut: Equatable {
    let pose: DrivePose
    /// The middle of each of our lanes, from left to right.
    let centres: [Double]
    let left, right: Double
    /// Lanes on the whole road.
    let total: Int
    var count: Int { centres.count }

    /// How far a place is to the right of where the cut was made.
    func offset(of point: ADASPoint) -> Double { (point.x - pose.x) * cos(pose.h) - (point.y - pose.y) * sin(pose.h) }
}

/// Lane detail around the car, as the display position needs it.
protocol LaneDetailSource: AnyObject {
    /// Lane detail surrounds the car right now.
    var isHere: Bool { get }
    /// Follows the car, to know which of several stacked roads it is on.
    func follow(_ pose: DrivePose)
    /// drawn: how far right of the pose the car was last drawn. allowed: lane counts the comma's map allows, to settle a doubtful outer lane.
    func cut(at pose: DrivePose, side: Double, drawn: Double, allowed: [Int]?) -> LaneCut?
    /// Whether traffic at a place comes the other way, seen from the pose's bearing. Nil when the lines don't say.
    func isOncoming(at pose: DrivePose, side: Double) -> Bool?
    func restart()
    /// Metres are measured from another place now.
    func use(_ plane: ADASPlane)
}
extension LaneDetailSource {
    func isOncoming(at pose: DrivePose, side: Double) -> Bool? { nil }
    func use(_ plane: ADASPlane) {}
}

final class LaneDetail: LaneDetailSource {
    struct Box {
        var minX = Double.infinity, minY = Double.infinity, maxX = -Double.infinity, maxY = -Double.infinity
        init(_ points: [ADASPoint]) {
            for p in points { minX = min(minX, p.x); minY = min(minY, p.y); maxX = max(maxX, p.x); maxY = max(maxY, p.y) }
        }
        init(minX: Double, minY: Double, maxX: Double, maxY: Double) { self.minX = minX; self.minY = minY; self.maxX = maxX; self.maxY = maxY }
        func contains(_ x: Double, _ y: Double, margin: Double = 0) -> Bool { x > minX - margin && x < maxX + margin && y > minY - margin && y < maxY + margin }
    }
    /// The heights along one raised road, within one map tile. Points are numbered from 0 again in every tile, so each tile's piece stays on its own.
    struct Curve {
        struct Point { let x, y, z: Double; let index: Int }
        var points: [Point]
        var fixed: Double?
    }
    struct Line {
        let points: [ADASPoint]
        let box: Box
        /// The edge of the road, an island and the like.
        let isEdge, isYellow, isSolid: Bool
        let elevationID: String?
        var curve: Curve?
    }
    struct Area {
        let rings: [[ADASPoint]]
        let box: Box
        /// An island, hatching or parking: road surface that isn't a lane.
        let isOff: Bool
        let elevationID: String?
        var curve: Curve?
        /// The tile this piece came from. Past it, the heights belong to the next tile.
        let tile: Box
    }
    /// An arrow painted on a lane. Traffic there drives the way it points.
    private struct Arrow { let pose: DrivePose; let elevationID: String?; var curve: Curve? }
    /// One feature of a vector tile, already in metres.
    struct Feature {
        enum Shape { case point(ADASPoint), lines([[ADASPoint]]), polygons([[[ADASPoint]]]) }
        let layer: String
        let properties: [String: Any]
        let shape: Shape
    }

    private struct Tile { var lines: [Line] = [], areas: [Area] = [], arrows: [Arrow] = [], curves: [String: Curve] = [:] }
    private struct Step { let pose: DrivePose; var heights: [Height] }
    /// A height the car could be at, and how unlikely that is.
    private struct Height { let z: Double; var cost: Double }

    private var tiles: [String: Tile] = [:]
    private var tileOrder: [String] = []
    private var lines: [Line] = []
    private var areas: [Area] = []
    private var arrows: [Arrow] = []
    private var curves: [String: [Curve]] = [:]
    private var path: [Step] = []
    private var before: [Height] = []
    private var heights: [Height] = []
    private var gap = 0.0
    private(set) var isHere = false
    /// What the tiles' metres are measured from.
    private(set) var plane: ADASPlane?
    var tileCount: Int { tiles.count }
    var tileKeys: Set<String> { Set(tiles.keys) }
    /// Height of the road the car is on, or nil before one is known.
    var height: Double? { heights.first?.z }

    private static let edges: Set<String> = ["edge", "road_island", "road_island_green", "bridge", "hatched_area", "non_driving_area", "parking_area"]
    private static let offRoad: Set<String> = ["road_island", "road_island_green", "hatched_area", "non_driving_area", "parking_area"]

    /// Lines of other kinds, such as crossings, aren't used.
    static let lineKinds = edges.union(["lanes"])
    /// The markings that say which way a lane goes. Others, such as words and bicycles, aren't used.
    static let arrowKinds: Set<String> = ["straight", "left", "right", "straight_left", "straight_right", "straight_left_right", "left_right", "slight_left", "slight_right",
                                          "merge_to_left", "merge_to_right", "dashed_straight", "dashed_left", "dashed_right", "dashed_straight_left", "dashed_straight_right"]

    // MARK: Tiles

    func has(tile: String) -> Bool { tiles[tile] != nil }

    func add(tile key: String, bounds: Box, features: [Feature]) { add([(key, bounds, features)]) }

    /// Several that came together. Sorting them in and walking the last 400 m again is the slow part, so that is done once for all of them.
    func add(_ all: [(key: String, bounds: Box, features: [Feature])]) {
        let known = tileOrder
        for next in all { sort(next.key, bounds: next.bounds, features: next.features) }
        guard tileOrder != known else { return }
        while tileOrder.count > 120 { tiles[tileOrder.removeFirst()] = nil }
        let kept = tileOrder.compactMap { tiles[$0] }
        lines = kept.flatMap(\.lines)
        areas = kept.flatMap(\.areas)
        arrows = kept.flatMap(\.arrows)
        curves = kept.reduce(into: [:]) { found, tile in for (id, curve) in tile.curves { found[id, default: []].append(curve) } }
        walkAgain()
    }

    private func sort(_ key: String, bounds: Box, features: [Feature]) {
        guard tiles[key] == nil else { return }
        var tile = Tile()
        for feature in features {
            let kind = feature.properties["class"] as? String ?? ""
            let id = feature.properties["3d_elevation_id"].map { "\($0)" }
            switch (feature.layer, feature.shape) {
            case ("hd_road_line", .lines(let all)):
                let edge = Self.edges.contains(kind)
                guard Self.lineKinds.contains(kind) else { continue }
                let type = (feature.properties["line_type"] ?? feature.properties["type"]) as? String ?? ""
                for points in all where points.count > 1 {
                    tile.lines.append(Line(points: points, box: Box(points), isEdge: edge, isYellow: feature.properties["color"] as? String == "yellow",
                                           isSolid: type == "solid" || type == "double", elevationID: id))
                }
            case ("hd_road_polygon", .polygons(let all)):
                for rings in all { if let outer = rings.first { tile.areas.append(Area(rings: rings, box: Box(outer), isOff: Self.offRoad.contains(kind), elevationID: id, tile: bounds)) } }
            case ("hd_road_point", .point(let at)):
                guard kind == "road_marking", Self.arrowKinds.contains(feature.properties["type"] as? String ?? ""), let angle = Self.number(feature.properties["angle"]) else { continue }
                tile.arrows.append(Arrow(pose: DrivePose(x: at.x, y: at.y, h: angle * .pi / 180), elevationID: id))
            case ("hd_road_elevation", _):
                addHeight(feature, id: id, to: &tile)
            default: continue
            }
        }
        for key in tile.curves.keys { tile.curves[key]?.points.sort { $0.index < $1.index } }
        for i in tile.lines.indices { tile.lines[i].curve = tile.lines[i].elevationID.flatMap { tile.curves[$0] } }
        for i in tile.arrows.indices { tile.arrows[i].curve = tile.arrows[i].elevationID.flatMap { tile.curves[$0] } }
        for i in tile.areas.indices { tile.areas[i].curve = tile.areas[i].elevationID.flatMap { tile.curves[$0] } }
        guard !tile.lines.isEmpty || !tile.areas.isEmpty else { return }
        tiles[key] = tile
        tileOrder.append(key)
    }

    private static func number(_ value: Any?) -> Double? { (value as? NSNumber)?.doubleValue ?? value as? Double ?? (value as? Int).map(Double.init) }

    private func addHeight(_ feature: Feature, id: String?, to tile: inout Tile) {
        let p = feature.properties, new = p["version"] as? String == "1.0.1", isPoint = p["type"] as? String == "curve_point"
        func number(_ key: String) -> Double? { Self.number(p[key]) }
        let raw = isPoint ? (new ? number("height") : number("height_relative").map { $0 * 5 }) : (new ? number("fixed_height") : number("fixed_height_relative").map { $0 * 5 })
        guard let id, let raw, raw.isFinite else { return }
        var curve = tile.curves[id] ?? Curve(points: [])
        if case .point(let at) = feature.shape { curve.points.append(.init(x: at.x, y: at.y, z: raw / 1e4, index: Int(number("elevation_idx") ?? 0))) }
        else if curve.fixed == nil { curve.fixed = raw / 1e4 }
        tile.curves[id] = curve
    }

    func use(_ next: ADASPlane) {
        guard plane != next else { return }
        plane = next
        removeAll()
    }

    func removeAll() {
        tiles = [:]; tileOrder = []; lines = []; areas = []; arrows = []; curves = [:]; isHere = false
        restart()
    }

    // MARK: Heights

    fileprivate static func inside(_ rings: [[ADASPoint]], _ x: Double, _ y: Double) -> Bool {
        var inside = false
        for ring in rings where !ring.isEmpty {
            var j = ring.count - 1
            for i in ring.indices {
                let a = ring[i], b = ring[j]
                if (a.y > y) != (b.y > y), x < (b.x - a.x) * (y - a.y) / (b.y - a.y) + a.x { inside.toggle() }
                j = i
            }
        }
        return inside
    }

    /// Height of one surface or line at a point. 0 when Mapbox draws it on the ground, nil when it is raised but its heights haven't arrived.
    private func height(id: String?, own: Curve?, _ x: Double, _ y: Double) -> Double? {
        guard let id else { return 0 }
        var best: Double?, nearest = Double.infinity
        for curve in own.map({ [$0] }) ?? curves[id] ?? [] {
            if let fixed = curve.fixed { if best == nil { best = fixed }; continue }
            for (a, b) in zip(curve.points, curve.points.dropFirst()) where b.index - a.index == 1 {
                let dx = b.x - a.x, dy = b.y - a.y, length = dx * dx + dy * dy
                guard length > 0 else { continue }
                let u = ADASMath.clamp(((x - a.x) * dx + (y - a.y) * dy) / length, 0, 1), off = hypot(x - a.x - dx * u, y - a.y - dy * u)
                if off < nearest { nearest = off; best = a.z + (b.z - a.z) * u }
            }
        }
        return best
    }

    /// On the car's own level, and not a road above or below.
    private func isLevel(id: String?, own: Curve?, _ x: Double, _ y: Double) -> Bool {
        guard let here = height, let z = height(id: id, own: own, x, y) else { return true }
        return abs(z - here) < 2.5
    }

    /// Every road surface at or within 3 m of a place. The cost grows with the distance.
    private func floors(_ pose: DrivePose) -> [Height] {
        var found: [Height] = []
        let s = sin(pose.h), k = cos(pose.h), near = areas.filter { $0.box.contains(pose.x, pose.y, margin: 3) }
        for off in [0, 1.5, -1.5, 3, -3] {
            for area in near {
                let x = pose.x + k * off, y = pose.y - s * off
                guard x >= area.tile.minX, x <= area.tile.maxX, y >= area.tile.minY, y <= area.tile.maxY, Self.inside(area.rings, x, y),
                      let z = height(id: area.elevationID, own: area.curve, x, y), !found.contains(where: { abs($0.z - z) < 0.4 }) else { continue }
                found.append(Height(z: z, cost: abs(off) * 0.03))
            }
        }
        return found
    }

    func restart() { path = []; before = []; heights = []; gap = 0 }

    /// Which of several stacked roads the car is on. It follows the last 400 m driven and keeps every height that could be true, each with a cost
    /// for climbing or dropping faster than a road does. A gap in the map costs nothing, and the height holds.
    func follow(_ pose: DrivePose) {
        isHere = areas.contains { !$0.isOff && $0.box.contains(pose.x, pose.y, margin: 12) }
        if let last = path.last, last.pose.point.distance(to: pose.point) < 3 { return }
        path.append(Step(pose: pose, heights: []))
        walk(path.count - 1)
        if path.count > 135 { before = path.removeFirst().heights }
    }

    /// Tiles that arrive late can change which road it was all along.
    private func walkAgain() {
        heights = before
        gap = 0
        for i in path.indices { walk(i) }
    }

    private func walk(_ i: Int) {
        let pose = path[i].pose, driven = i > 0 ? pose.point.distance(to: path[i - 1].pose.point) : 3, floors = self.floors(pose)
        guard !floors.isEmpty else {
            gap += driven
            path[i].heights = heights
            return
        }
        let far = driven + gap
        gap = 0
        if heights.isEmpty {
            heights = floors.map { Height(z: $0.z, cost: $0.cost + abs($0.z) * 0.02) }
        } else {
            var next = floors.map { floor in
                Height(z: floor.z, cost: floor.cost + (heights.map { $0.cost + max(0, abs(floor.z - $0.z) - 0.12 * far - 0.3) * 5 + abs(floor.z - $0.z) * 0.05 }.min() ?? 0))
            }
            for old in heights where !floors.contains(where: { abs($0.z - old.z) < 0.12 * far + 0.5 }) { next.append(Height(z: old.z, cost: old.cost + 0.3 * driven)) }
            let least = next.map(\.cost).min() ?? 0
            heights = Array(next.filter { $0.cost < least + 40 }.map { Height(z: $0.z, cost: $0.cost - least) }.stableSorted { $0.cost < $1.cost }.prefix(6))
        }
        heights = heights.stableSorted { $0.cost < $1.cost }
        path[i].heights = heights
    }

    /// The height at a place close to one whose height is known, on the same road. Nil if that road isn't there.
    func height(at pose: DrivePose, near z: Double, within distance: Double) -> Double? {
        floors(pose).filter { abs($0.z - z) < 0.12 * distance + 0.6 }.min { abs($0.z - z) < abs($1.z - z) }?.z
    }

    /// Heights every 5 m along the path over the road under the car, for lifting the overlay with the road. Up to 100 m.
    func profile(at pose: DrivePose, path: [Double]) -> (ground: Double, ahead: [Double]) {
        let ground = height.flatMap { height(at: pose, near: $0, within: 6) ?? $0 } ?? 0
        var z = ground, slope = 0.0, ahead = [0.0]
        for i in 1...20 {
            let x = Double(i) * 5, place = pose.place(ahead: x, left: ADASMath.at(ADASFrame.pathX, path, x))
            if isHere, x <= 75, let next = height(at: DrivePose(x: place.x, y: place.y, h: pose.h), near: z + slope * 5, within: 5) { slope = (next - z) / 5; z = next }
            else { slope *= 0.8; z += slope * 5 }
            ahead.append(z - ground)
        }
        return (ground, ahead)
    }

    // MARK: What hides what

    /// Whether a road above hides a place from the camera. `z` and the camera's height are metres above the ground, as Mapbox draws them.
    func isHidden(_ place: ADASPoint, z: Double, from eye: ADASEye) -> Bool {
        guard eye.height > z + 1 else { return false }
        return areas.contains { area in
            guard area.elevationID != nil, area.box.maxX > min(place.x, eye.place.x), area.box.minX < max(place.x, eye.place.x),
                  area.box.maxY > min(place.y, eye.place.y), area.box.minY < max(place.y, eye.place.y) else { return false }
            // Where the line of sight comes up to the height of that road. Roads slope, so its height is looked up again there.
            var at = place, level = height(id: area.elevationID, own: area.curve, place.x, place.y) ?? 0
            for _ in 0..<3 {
                guard level > z + 1, level < eye.height else { return false }
                let share = (level - z) / (eye.height - z)
                at = ADASPoint(x: ADASMath.lerp(place.x, eye.place.x, share), y: ADASMath.lerp(place.y, eye.place.y, share))
                level = height(id: area.elevationID, own: area.curve, at.x, at.y) ?? 0
            }
            return level > z + 1 && Self.inside(area.rings, at.x, at.y)
        }
    }

    // MARK: Drawing

    /// The lanes near the car as flat shapes. `own` is the road the car is on, which goes on top of any road that crosses it.
    struct Drawing {
        enum Paint: String { case white = "#FFFFFF", yellow = "#E9B949", island = "#D9DCE6" }
        /// Outer edges, each followed by its holes.
        var road: [[[ADASPoint]]] = [], ownRoad: [[[ADASPoint]]] = []
        var marks: [Paint: [[ADASPoint]]] = [:], ownMarks: [Paint: [[ADASPoint]]] = [:]
        var isEmpty: Bool { road.isEmpty && ownRoad.isEmpty }
        /// Whether a place is on it, islands aside.
        func covers(_ p: ADASPoint) -> Bool { ownRoad.contains { LaneDetail.inside($0, p.x, p.y) } || road.contains { LaneDetail.inside($0, p.x, p.y) } }
    }

    /// `path`: where openpilot plans to go, metres to the left at ADASFrame.pathX. Everything is drawn flat, so heights only say what lies on top of what.
    func drawing(around pose: DrivePose, path: [Double], roads far: Double = 350, marks near: Double = 180) -> Drawing {
        var out = Drawing()
        // Where the car has been and will be, with the height of the road there.
        var places: [(point: ADASPoint, z: Double)] = self.path.suffix(25).compactMap { step in step.heights.first.map { (step.pose.point, $0.z) } }
        let ahead = profile(at: pose, path: path)
        for (i, z) in ahead.ahead.enumerated() where i <= 15 { places.append((pose.place(ahead: Double(i) * 5, left: ADASMath.at(ADASFrame.pathX, path, Double(i) * 5)), ahead.ground + z)) }

        func middle(_ area: Area) -> Double {
            guard area.elevationID != nil, let outer = area.rings.first, !outer.isEmpty else { return 0 }
            let p = outer[outer.count / 2]
            return height(id: area.elevationID, own: area.curve, p.x, p.y) ?? 0
        }
        var isOwn: [Bool] = []
        let around = areas.filter { $0.box.contains(pose.x, pose.y, margin: far) }, levels = around.map(middle)
        for area in around {
            let own = places.contains { place in
                area.box.contains(place.point.x, place.point.y) && Self.inside(area.rings, place.point.x, place.point.y)
                    && abs((height(id: area.elevationID, own: area.curve, place.point.x, place.point.y) ?? place.z) - place.z) < 1.5
            }
            isOwn.append(own)
            if area.isOff { if own { out.ownMarks[.island, default: []].append(area.rings[0]) } else { out.marks[.island, default: []].append(area.rings[0]) } }
            else if own { out.ownRoad.append(area.rings) } else { out.road.append(area.rings) }
        }

        let raised = around.indices.filter { levels[$0] > 1.5 }, mine = around.indices.filter { isOwn[$0] && !around[$0].isOff }
        for line in lines where !line.isEdge && line.box.contains(pose.x, pose.y, margin: near) {
            let paint: Drawing.Paint = line.isYellow ? .yellow : .white, half = line.isYellow ? 0.09 : 0.075
            var along = 0.0
            for (a, b) in zip(line.points, line.points.dropFirst()) {
                let length = a.distance(to: b), start = along
                along += length
                let x = (a.x + b.x) / 2, y = (a.y + b.y) / 2
                guard length > 0.01, hypot(x - pose.x, y - pose.y) < near + length else { continue }
                let z = height(id: line.elevationID, own: line.curve, x, y) ?? 0
                func level(_ i: Int) -> Double? {
                    let area = around[i]
                    return area.box.contains(x, y) && Self.inside(area.rings, x, y) ? height(id: area.elevationID, own: area.curve, x, y) ?? z : nil
                }
                let own = mine.contains { i in level(i).map { abs($0 - z) < 1.5 } ?? false }
                if !own, raised.contains(where: { i in level(i).map { $0 > z + 2 } ?? false }) { continue } // under a bridge
                let sx = (b.y - a.y) / length * half, sy = -(b.x - a.x) / length * half
                func stripe(_ from: Double, _ to: Double) {
                    let u = from / length, v = to / length
                    let p = ADASPoint(x: a.x + (b.x - a.x) * u, y: a.y + (b.y - a.y) * u), q = ADASPoint(x: a.x + (b.x - a.x) * v, y: a.y + (b.y - a.y) * v)
                    let ring = [ADASPoint(x: p.x + sx, y: p.y + sy), ADASPoint(x: q.x + sx, y: q.y + sy), ADASPoint(x: q.x - sx, y: q.y - sy), ADASPoint(x: p.x - sx, y: p.y - sy)]
                    if own { out.ownMarks[paint, default: []].append(ring) } else { out.marks[paint, default: []].append(ring) }
                }
                if line.isSolid { stripe(0, length); continue }
                var dash = (start / 9).rounded(.down) * 9 // 3 m of paint in every 9
                while dash < along {
                    let from = max(start, dash), to = min(along, dash + 3)
                    if to - from > 0.05 { stripe(from - start, to - start) }
                    dash += 9
                }
            }
        }
        return out
    }

    // MARK: Lanes

    private struct Mark { var from, to: Double; var isEdge, isYellow, isSolid: Bool }
    private struct Run {
        var left: Mark, right: Mark
        var centres: [Double] = [], edges: [Double]
        var doubtful: [(index: Int, isLane: Bool?)] = []
    }

    /// The lanes across the road at a place, in groups that end at yellow lines and at edges.
    private func runs(at pose: DrivePose, side: Double, allowed: [Int]?) -> [Run] {
        let x = pose.x, y = pose.y, s = sin(pose.h), k = cos(pose.h)
        let near = areas.filter { $0.box.contains(x, y, margin: 30) }
        func isRoad(_ off: Double) -> Bool {
            let px = x + k * off, py = y - s * off
            let here = near.filter { Self.inside($0.rings, px, py) && isLevel(id: $0.elevationID, own: $0.curve, px, py) }
            return here.contains { !$0.isOff } && !here.contains { $0.isOff }
        }
        var hits: [Mark] = []
        for line in lines where x >= line.box.minX - 30 && x <= line.box.maxX + 30 && y >= line.box.minY - 30 && y <= line.box.maxY + 30 {
            for (p, q) in zip(line.points, line.points.dropFirst()) {
                let ax = p.x - x, ay = p.y - y, bx = q.x - x, by = q.y - y, a = ax * s + ay * k, b = bx * s + by * k
                if (a > 0) == (b > 0) { continue }
                let u = a / (a - b), off = (ax + (bx - ax) * u) * k - (ay + (by - ay) * u) * s
                // only lines that run the car's way
                if abs(off) < 30, abs(b - a) > 0.85 * hypot(bx - ax, by - ay), isLevel(id: line.elevationID, own: line.curve, x + k * off, y - s * off) {
                    hits.append(Mark(from: off, to: off, isEdge: line.isEdge, isYellow: line.isYellow, isSolid: line.isSolid && !line.isEdge))
                }
            }
        }
        var marks: [Mark] = []
        for hit in hits.stableSorted(by: { $0.from < $1.from }) {
            if let last = marks.last, hit.from - last.from < 1 { // both stripes of a double line are one line
                marks[marks.count - 1].to = hit.from
                marks[marks.count - 1].isEdge = last.isEdge || hit.isEdge
                marks[marks.count - 1].isYellow = last.isYellow || hit.isYellow
                marks[marks.count - 1].isSolid = last.isSolid || hit.isSolid
            } else { marks.append(hit) }
        }

        var runs: [Run] = []
        for (p, q) in zip(marks, marks.dropFirst()) {
            let width = q.from - p.to, isLane = width > 2.2 && width < 7 && isRoad((p.to + q.from) / 2)
            if runs.isEmpty || p.isYellow || p.isEdge { runs.append(Run(left: p, right: q, edges: [p.to])) }
            var run = runs.removeLast()
            if isLane {
                // a gap between a solid white line and the road's edge is either a turn lane or a shoulder
                if (q.isEdge && p.isSolid && !p.isYellow) || (p.isEdge && q.isSolid && !q.isYellow) {
                    run.doubtful.append((run.centres.count, allowed?.isEmpty == false ? nil : width > 3.2))
                }
                // an extra-wide lane has parking or a shoulder on its outer side
                let wide = width > 4.6, half = wide ? 1.75 : width / 2, outer = side > 0 ? q.isEdge : p.isEdge
                run.centres.append(wide && !outer ? (p.to + q.from) / 2 : side > 0 ? p.to + half : q.from - half)
                run.edges.append(q.from)
            }
            run.right = q
            runs.append(run)
        }
        return runs
    }

    /// Two things say which way traffic goes at a place, and they must not disagree: the arrows on its lanes, and the yellow lines.
    /// Near a junction an island often lies between the two ways, with no yellow line beside it. There the arrows are all there is.
    func isOncoming(at pose: DrivePose, side: Double) -> Bool? {
        let arrow = arrowSays(at: pose, side: side), line = yellowSays(at: pose, side: side)
        if let arrow, let line, arrow != line { return nil }
        return arrow ?? line
    }

    /// The lanes that a place belongs to, looking `ahead` metres past it.
    private func run(at pose: DrivePose, ahead: Double, side: Double) -> Run? {
        let place = pose.place(ahead: ahead, left: 0)
        return runs(at: DrivePose(x: place.x, y: place.y, h: pose.h), side: side, allowed: nil).first { !$0.centres.isEmpty && $0.left.from < 0 && $0.right.to > 0 }
    }

    /// The nearest arrow in the same lanes. They are painted before a stop line, so for a car that faces us they are past it, and for one that goes our way before it.
    private func arrowSays(at pose: DrivePose, side: Double) -> Bool? {
        let s = sin(pose.h), k = cos(pose.h)
        var near: [(ahead: Double, off: Double, isOncoming: Bool)] = []
        for arrow in arrows {
            let dx = arrow.pose.x - pose.x, dy = arrow.pose.y - pose.y, ahead = dx * s + dy * k, off = dx * k - dy * s, along = cos(arrow.pose.h - pose.h)
            guard abs(off) < 15, abs(along) > 0.9, along < 0 ? ahead > -8 && ahead < 45 : ahead > -20 && ahead < 10, // further on lies the other side of the junction
                  isLevel(id: arrow.elevationID, own: arrow.curve, arrow.pose.x, arrow.pose.y) else { continue }
            near.append((ahead, off, along < 0))
        }
        for arrow in near.stableSorted(by: { abs($0.ahead) < abs($1.ahead) }).prefix(4) {
            if let run = run(at: pose, ahead: arrow.ahead, side: side), arrow.off > run.left.to, arrow.off < run.right.from { return arrow.isOncoming }
        }
        return nil
    }

    /// A yellow line has oncoming traffic on its other side, or is the inner edge of a one-way road. So a car with yellow only on its outer side comes the other way.
    /// It looks at the car and a little past it as well, because a car that waits at a junction stands where the lines have just ended. Between two yellow lines nothing is certain.
    private func yellowSays(at pose: DrivePose, side: Double) -> Bool? {
        var answer: Bool?
        for ahead in [0.0, 6, 12, 20, 30] {
            if ahead > 12, answer != nil { break } // the road can bend or widen that far on
            guard let run = run(at: pose, ahead: ahead, side: side) else { continue }
            let inner = side > 0 ? run.left : run.right, outer = side > 0 ? run.right : run.left
            guard inner.isYellow != outer.isYellow else { continue }
            if let answer, answer != outer.isYellow { return nil }
            answer = outer.isYellow
        }
        return answer
    }

    func cut(at pose: DrivePose, side: Double, drawn: Double, allowed: [Int]?) -> LaneCut? {
        var runs = runs(at: pose, side: side, allowed: allowed)
        for i in runs.indices {
            for gap in runs[i].doubtful.reversed() {
                let n = runs[i].centres.count, counts = allowed ?? []
                if n < 2 || gap.isLane ?? (counts.contains(n) || !counts.contains(n - 1)) { continue }
                runs[i].centres.remove(at: gap.index)
                if gap.index == 0 { runs[i].edges.removeFirst(); runs[i].left.to = runs[i].edges[0] }
                else { runs[i].edges.remove(at: gap.index + 1); runs[i].right.from = runs[i].edges.last ?? runs[i].right.from }
            }
        }
        // our side of the road never has the yellow line on its outer side
        func far(_ run: Run) -> Double { max(0, run.left.from - drawn, drawn - run.right.from) }
        let ours = runs.filter { !$0.centres.isEmpty && !(side > 0 ? $0.right : $0.left).isYellow }.stableSorted { far($0) < far($1) }
        guard let best = ours.first, far(best) <= 5 else { return nil }
        return LaneCut(pose: pose, centres: best.centres, left: best.left.to, right: best.right.from, total: runs.reduce(0) { $0 + $1.centres.count })
    }
}

private extension Array {
    /// Equal elements keep their order. Swift's own sort doesn't promise that.
    func stableSorted(by isBefore: (Element, Element) -> Bool) -> [Element] {
        enumerated().sorted { a, b in isBefore(a.element, b.element) || (!isBefore(b.element, a.element) && a.offset < b.offset) }.map(\.element)
    }
}
