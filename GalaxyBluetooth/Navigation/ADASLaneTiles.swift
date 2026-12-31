import Foundation

// Turns what Mapbox answers about its lane detail into the tiles that LaneDetail works with. No map types, so it can be tested.

/// One feature as the map hands it over: in degrees, and with no word on which tile it came from.
struct LaneDetailPiece: @unchecked Sendable { // the values are only strings and numbers
    struct Place { let longitude, latitude: Double }
    enum Shape { case point(Place), lines([[Place]]), polygons([[[Place]]]) }
    let layer: String
    let properties: [String: Any]
    let shape: Shape

    /// The outlines of a surface.
    var places: [Place] {
        guard case .polygons(let all) = shape else { return [] }
        return all.flatMap { $0.first ?? [] }
    }
}

struct LaneDetailTile {
    let zoom, x, y: Int
    var pieces: [LaneDetailPiece]
    var key: String { "\(zoom)/\(x)/\(y)" }

    /// The square it covers. Its roads reach a little past that, but their heights there belong to the next tile.
    func box(on plane: ADASPlane) -> LaneDetail.Box {
        let n = pow(2, Double(zoom))
        func longitude(_ i: Int) -> Double { Double(i) / n * 360 - 180 }
        func latitude(_ i: Int) -> Double { atan(sinh(.pi * (1 - 2 * Double(i) / n))) * 180 / .pi }
        let low = plane.point(latitude: latitude(y + 1), longitude: longitude(x)), high = plane.point(latitude: latitude(y), longitude: longitude(x + 1))
        return .init(minX: low.x, minY: low.y, maxX: high.x, maxY: high.y)
    }

    func features(on plane: ADASPlane) -> [LaneDetail.Feature] {
        func line(_ places: [LaneDetailPiece.Place]) -> [ADASPoint] { places.map { plane.point(latitude: $0.latitude, longitude: $0.longitude) } }
        return pieces.map { piece in
            let shape: LaneDetail.Feature.Shape = switch piece.shape {
            case .point(let place): .point(plane.point(latitude: place.latitude, longitude: place.longitude))
            case .lines(let all): .lines(all.map(line))
            case .polygons(let all): .polygons(all.map { $0.map(line) })
            }
            return .init(layer: piece.layer, properties: piece.properties, shape: shape)
        }
    }
}

enum LaneDetailTiles {
    /// Ask for the layers in this order.
    static let layers = ["hd_road_elevation", "hd_road_polygon", "hd_road_line", "hd_road_point"]
    /// All that LaneDetail reads.
    static let keys: Set<String> = ["class", "color", "line_type", "type", "angle", "version", "3d_elevation_id", "elevation_idx", "height", "height_relative", "fixed_height", "fixed_height_relative"]
    /// Road surfaces reach this far past their tile, as a share of its width. Lines reach half a tile and heights a whole one, so only surfaces say which tile it is.
    private static let margin = 0.055

    /// The numbers along a raised road start again in every tile, so each tile's pieces have to stay together.
    /// The map answers tile by tile, and layer by layer within a tile. So a layer that comes round again starts the next tile.
    /// If the surfaces in one group don't fit in one tile, the answer came in another order. Then nothing is certain, heights least of all, and the group is left out.
    /// A group with no surface holds only the ends of its neighbours' lines.
    /// `zooms`: the zoom levels the map has loaded tiles at, if it said.
    static func split(_ pieces: [LaneDetailPiece], zooms: Set<Int> = []) -> [LaneDetailTile] {
        let levels = (zooms.isEmpty ? Set(12...18) : zooms).sorted(by: >)
        var groups: [[LaneDetailPiece]] = [], rank = Int.max
        for piece in pieces {
            guard let next = layers.firstIndex(of: piece.layer) else { continue }
            if next < rank { groups.append([]) }
            rank = next
            groups[groups.count - 1].append(piece)
        }
        var seen: Set<String> = []
        return groups.compactMap { group in
            guard let at = home(group.filter { $0.layer == "hd_road_polygon" }, levels) else { return nil }
            let tile = LaneDetailTile(zoom: at.zoom, x: at.x, y: at.y, pieces: group)
            return seen.insert(tile.key).inserted ? tile : nil
        }
    }

    /// 0 to 1 across the world, east and south.
    fileprivate static func world(_ place: LaneDetailPiece.Place) -> (x: Double, y: Double) {
        let s = sin(min(85, max(-85, place.latitude)) * .pi / 180)
        return (place.longitude / 360 + 0.5, 0.5 - log((1 + s) / (1 - s)) / (4 * .pi))
    }

    /// The tiles the car is on and will be on over the next 300 m, if it goes straight on.
    static func ahead(of pose: DrivePose, on plane: ADASPlane, zoom: Int) -> Set<String> {
        let n = pow(2, Double(zoom))
        return Set(stride(from: 0.0, through: 300, by: 50).map { ahead in
            let place = plane.coordinate(pose.place(ahead: ahead, left: 0)), at = world(.init(longitude: place.longitude, latitude: place.latitude))
            return LaneDetailTile(zoom: zoom, x: Int((at.x * n).rounded(.down)), y: Int((at.y * n).rounded(.down)), pieces: []).key
        })
    }

    /// The smallest tile that holds all of these surfaces.
    private static func home(_ surfaces: [LaneDetailPiece], _ levels: [Int]) -> (zoom: Int, x: Int, y: Int)? {
        let places = surfaces.flatMap(\.places).map(world)
        guard let minX = places.map(\.x).min(), let maxX = places.map(\.x).max(), let minY = places.map(\.y).min(), let maxY = places.map(\.y).max() else { return nil }
        for zoom in levels {
            let n = pow(2, Double(zoom)), x = ((minX + maxX) / 2 * n).rounded(.down), y = ((minY + maxY) / 2 * n).rounded(.down)
            if minX * n >= x - margin, minY * n >= y - margin, maxX * n <= x + 1 + margin, maxY * n <= y + 1 + margin { return (zoom, Int(x), Int(y)) }
        }
        return nil
    }

    /// Where the Standard style gets its lanes from. The name isn't documented, so it is read from the style itself: the source of a layer that draws lanes, else a source named like them.
    static func source(in style: Data) -> String? {
        guard let root = try? JSONSerialization.jsonObject(with: style) as? [String: Any] else { return nil }
        func search(_ style: [String: Any]) -> String? {
            let sources = style["sources"] as? [String: Any] ?? [:]
            func url(_ name: String) -> String? { ((sources[name] as? [String: Any])?["url"] as? String).flatMap { $0.hasPrefix("mapbox://") ? $0 : nil } }
            for layer in style["layers"] as? [[String: Any]] ?? [] where (layer["source-layer"] as? String).map(layers.contains) == true {
                if let name = layer["source"] as? String, let url = url(name) { return url }
            }
            for name in sources.keys.sorted() {
                if let url = url(name), [name, url].contains(where: { $0.contains("hd-road") || $0.contains("hd_road") }) { return url }
            }
            for part in style["imports"] as? [[String: Any]] ?? [] {
                if let data = part["data"] as? [String: Any], let url = search(data) { return url }
            }
            return nil
        }
        return search(root)
    }

    /// The names of a style's sources, to say what was there instead.
    static func names(in style: Data) -> String {
        guard let root = try? JSONSerialization.jsonObject(with: style) as? [String: Any] else { return "something that isn't a style" }
        func all(_ style: [String: Any]) -> [String] {
            (style["sources"] as? [String: Any] ?? [:]).keys.sorted() + (style["imports"] as? [[String: Any]] ?? []).flatMap { ($0["data"] as? [String: Any]).map(all) ?? ["import " + ($0["id"] as? String ?? "?")] }
        }
        return all(root).joined(separator: ", ")
    }
}

/// Handing over all lanes at once costs the map a frame or two, because every shape is turned into Swift's own on the main thread. So they are asked for in parts, one in each frame.
/// Every part holds all surfaces, because only those say which tile the rest belongs to, and its own share of the rest.
enum LaneDetailParts {
    /// Shapes that a part should hold. 1,500 at once took about 50 ms.
    static let size = 270, most = 12

    /// How many parts it takes for as many shapes as the last answer held.
    static func count(shapes: Int, surfaces: Int) -> Int { min(most, max(1, Int((Double(max(0, shapes - surfaces)) / Double(max(size / 3, size - surfaces))).rounded(.up)))) }

    /// What is asked for in part `i` of `n`. Shapes are dealt out by the number of the road they belong to, else by an arrow's angle, else by the length of a name.
    static func filter(_ i: Int, of n: Int) -> [Any] {
        func has(_ key: String, _ values: Set<String>) -> [Any] { ["match", ["get", key] as [Any], values.sorted(), true, false] }
        let number: [Any] = ["to-number", ["coalesce", ["get", "3d_elevation_id"], ["get", "angle"], ["length", ["to-string", ["get", "type"]] as [Any]] as [Any]] as [Any], 0]
        let used: [Any] = ["any", ["!", ["has", "class"]] as [Any], has("class", LaneDetail.lineKinds), ["all", ["==", ["get", "class"], "road_marking"] as [Any], has("type", LaneDetail.arrowKinds)] as [Any]]
        return ["any", has("type", ["drive", "non-driving"]), ["all", used, ["==", ["%", number, n] as [Any], i] as [Any]] as [Any]]
    }
    /// All of it, except the trees, which nothing here uses.
    static let whole: [Any] = ["!=", ["get", "class"], "tree"]

    /// The same in Swift, to check the map's answers.
    static func uses(_ piece: LaneDetailPiece) -> Bool {
        let kind = piece.properties["class"] as? String ?? "", type = piece.properties["type"] as? String ?? ""
        switch piece.layer {
        case "hd_road_line": return LaneDetail.lineKinds.contains(kind)
        case "hd_road_point": return kind == "road_marking" && LaneDetail.arrowKinds.contains(type)
        default: return true
        }
    }

    /// The parts as one answer again, in the order that LaneDetailTiles.split needs. In a single part, nothing may lie between the surfaces of two tiles, so where one tile ends
    /// comes from all parts together. A tile that the map loaded or dropped in the meantime isn't in every part and is left out. The next question gets it.
    /// Nil when the heights of two tiles can't be told apart, as after a tile with heights and no surface. Only the whole question helps then.
    static func join(_ parts: [[LaneDetailPiece]]) -> [LaneDetailPiece]? {
        guard parts.count > 1, let first = parts.first else { return parts.first ?? [] }
        func name(_ piece: LaneDetailPiece) -> String {
            let places = piece.places
            return places.first.map { "\($0.longitude) \($0.latitude) \(places.count) \(places[places.count / 2].longitude)" } ?? ""
        }
        func isSurface(_ piece: LaneDetailPiece) -> Bool { piece.layer == "hd_road_polygon" }
        let surfaces = first.filter(isSurface), names = surfaces.map(name)
        // For each part, which of its surfaces is which of the first part's.
        var shared = Array(repeating: true, count: names.count), matches: [[Int?]] = []
        for part in parts {
            let own = part.filter(isSurface).map(name)
            guard own != names else { matches.append(Array(names.indices)); continue }
            var gone = Set<Int>(), new = Set<Int>()
            for change in own.difference(from: names) {
                switch change {
                case .remove(let i, _, _): gone.insert(i)
                case .insert(let i, _, _): new.insert(i)
                }
            }
            for i in gone { shared[i] = false }
            var left = names.indices.filter { !gone.contains($0) }[...]
            matches.append(own.indices.map { new.contains($0) ? nil : left.popFirst() })
        }
        // Between two surfaces: the rest of the tile before, and the heights of the tile after, which come first in it.
        struct Gap { var lines: [LaneDetailPiece] = [], points: [LaneDetailPiece] = [], heights: [LaneDetailPiece] = [] }
        var gaps = Array(repeating: Gap(), count: names.count + 1)
        for (part, match) in zip(parts, matches) {
            var at = 0, seen = 0, isBroken = false, heights: [LaneDetailPiece] = []
            for piece in part {
                if isSurface(piece) {
                    defer { seen += 1 }
                    if let i = match[seen], shared[i] {
                        gaps[i].heights += heights
                        at = i + 1
                        isBroken = false
                    } else { isBroken = true } // a tile that isn't in every part, up to the next one that is
                    heights = []
                } else if piece.layer == "hd_road_elevation" {
                    isBroken = true
                    heights.append(piece)
                } else {
                    heights = []
                    guard !isBroken else { continue }
                    if piece.layer == "hd_road_line" { gaps[at].lines.append(piece) } else { gaps[at].points.append(piece) }
                }
            }
        }
        /// The numbers along a road start again in every tile, so within one tile none comes twice.
        func isMixed(_ heights: [LaneDetailPiece]) -> Bool {
            var seen = Set<String>()
            return heights.contains { piece in
                guard let road = piece.properties["3d_elevation_id"], let number = piece.properties["elevation_idx"] else { return false }
                return !seen.insert("\(road) \(number)").inserted
            }
        }
        var all: [LaneDetailPiece] = [], waiting = Gap()
        for i in 0...names.count {
            // A surface that was left out leaves its gap to the next.
            waiting.lines += gaps[i].lines; waiting.points += gaps[i].points; waiting.heights += gaps[i].heights
            guard i == names.count || shared[i] else { continue }
            if i < names.count, isMixed(waiting.heights) { return nil }
            all += waiting.lines + waiting.points + waiting.heights
            waiting = Gap()
            if i < names.count { all.append(surfaces[i]) }
        }
        return all
    }
}

/// When to ask the map for its lanes. An answer holds every lane of every loaded tile, thousands of shapes, and handing them over can cost the map a frame.
/// So it asks for what is near and not known yet, and for the rest only now and then.
struct LaneDetailReader {
    struct Tile: Hashable { let zoom, x, y: Int; var key: String { "\(zoom)/\(x)/\(y)" } }

    /// Came in since the last question. `isStale` alone means that nobody knows which.
    private var news: Set<Tile> = []
    private var isStale = true
    private var zoom: Int?
    private var askedAt = -Double.infinity, lookedAt = -Double.infinity
    private var askedFrom: ADASPoint?
    private var asked: Set<String> = []
    /// Ahead of the car and without a lane when we last asked. No use asking again soon.
    private var blank: Set<String> = []

    /// The map loaded a tile, or something that it didn't name.
    mutating func came(_ tile: Tile?) {
        isStale = true
        guard let tile else { isUnnamed = true; return }
        zoom = max(zoom ?? 0, tile.zoom)
        news.insert(tile)
    }
    private var isUnnamed = true

    /// `isPatient` when nothing on screen is drawn from these lanes, so that only the road near the car matters.
    mutating func wants(at now: Double, from pose: DrivePose, on plane: ADASPlane, known: Set<String>, isPatient: Bool) -> Bool {
        let since = now - askedAt
        guard since > 0.4, now - lookedAt > 0.1 else { return false }
        lookedAt = now
        if isStale {
            return !isPatient || isUnnamed || since > 5 || news.contains { tile in
                let box = LaneDetailTile(zoom: tile.zoom, x: tile.x, y: tile.y, pieces: []).box(on: plane)
                return stride(from: 0.0, through: 300, by: 50).contains { let p = pose.place(ahead: $0, left: 0); return box.contains(p.x, p.y, margin: 150) }
            }
        }
        // Tiles can also come from memory, which says nothing.
        guard since > 5 || askedFrom.map({ $0.distance(to: pose.point) > 40 }) ?? true else { return false }
        guard let zoom else { return true }
        let missing = LaneDetailTiles.ahead(of: pose, on: plane, zoom: zoom).subtracting(known)
        return !(since > 5 || !isPatient ? missing : missing.subtracting(blank)).isEmpty
    }

    mutating func ask(at now: Double, from pose: DrivePose, on plane: ADASPlane) {
        askedAt = now
        askedFrom = pose.point
        asked = zoom.map { LaneDetailTiles.ahead(of: pose, on: plane, zoom: $0) } ?? []
        news = []
        isStale = false
        isUnnamed = false
    }
    mutating func answered(known: Set<String>) { blank = asked.subtracting(known) }
}

/// How high the road is under the car and ahead of it, eased, so that the overlay and the camera climb with it.
/// Never below the ground: Mapbox can't draw our shapes there, so on a sunken road they stay at street level.
struct ADASLift: Equatable {
    /// Metres above the ground, every 5 m from the car to 100 m ahead.
    private(set) var heights = [Double](repeating: 0, count: 21)
    var ground: Double { heights[0] }
    var isRaised: Bool { heights.contains { $0 > 0.05 } }

    /// At a distance ahead of the car, or behind it when negative.
    func at(_ ahead: Double) -> Double {
        if ahead <= 0 { return max(0, heights[0] + (heights[1] - heights[0]) / 5 * max(ahead, -15)) }
        let i = min(19, Int(ahead / 5))
        return ADASMath.lerp(heights[i], heights[i + 1], min(1, ahead / 5 - Double(i)))
    }

    /// `profile` is LaneDetail's answer, or nil for a road on the ground. `jumps` when there is no time to ease in, as in a held picture.
    mutating func step(to profile: (ground: Double, ahead: [Double])?, dt: Double, jumps: Bool = false) {
        let share = jumps ? 1 : 1 - pow(0.9, dt * 60)
        for i in heights.indices {
            let want = max(0, profile.map { $0.ground + ($0.ahead.indices.contains(i) ? $0.ahead[i] : 0) } ?? 0)
            heights[i] += (want - heights[i]) * share
            if want == 0, heights[i] < 0.01 { heights[i] = 0 }
        }
    }

    /// The same view from a camera raised by the height of the road, as a point ahead of the car to look at on the ground, and a change of zoom.
    /// `camera` is its distance to the car in metres, and `pitch` its tilt from straight down in degrees.
    func camera(distance camera: Double, pitch: Double) -> (ahead: Double, zoom: Double) {
        let tilt = min(80, max(0, pitch)) * .pi / 180
        return (ground * tan(tilt), log2(camera / (camera + ground / cos(tilt))))
    }
}
