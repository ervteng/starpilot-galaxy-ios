import Foundation

// Turns what Mapbox answers about its lane detail into the tiles that LaneDetail works with. No map types, so it can be tested.

/// One feature as the map hands it over: in degrees, and with no word on which tile it came from.
struct LaneDetailPiece: @unchecked Sendable { // the values are only strings and numbers
    struct Place { let longitude, latitude: Double }
    enum Shape { case point(Place), lines([[Place]]), polygons([[[Place]]]) }
    let layer: String
    let properties: [String: Any]
    let shape: Shape

    fileprivate var places: [Place] {
        switch shape {
        case .point(let place): [place]
        case .lines(let all): all.flatMap { $0 }
        case .polygons(let all): all.flatMap { $0.first ?? [] }
        }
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
    static let layers = ["hd_road_elevation", "hd_road_polygon", "hd_road_line"]
    /// All that LaneDetail reads.
    static let keys: Set<String> = ["class", "color", "line_type", "type", "version", "3d_elevation_id", "elevation_idx", "height", "height_relative", "fixed_height", "fixed_height_relative"]
    /// How far a tile's shapes reach past it, as a share of its width.
    private static let margin = 0.08

    /// The numbers along a raised road start again in every tile, so each tile's pieces have to stay together.
    /// The map answers tile by tile, and layer by layer within a tile. So a layer that comes round again starts the next tile.
    /// Pieces that then don't fit in one tile are sorted by where they are.
    /// `zooms`: the zoom levels the map has loaded tiles at, if it said.
    static func split(_ pieces: [LaneDetailPiece], zooms: Set<Int> = []) -> [LaneDetailTile] {
        let levels = (zooms.isEmpty ? Set(12...18) : zooms).sorted(by: >)
        var runs: [[LaneDetailPiece]] = [], rank = Int.max
        for piece in pieces {
            guard let next = layers.firstIndex(of: piece.layer) else { continue }
            if next < rank { runs.append([]) }
            rank = next
            runs[runs.count - 1].append(piece)
        }
        var tiles: [LaneDetailTile] = [], places: [String: Int] = [:]
        func put(_ pieces: [LaneDetailPiece], _ at: (zoom: Int, x: Int, y: Int)) {
            let tile = LaneDetailTile(zoom: at.zoom, x: at.x, y: at.y, pieces: pieces)
            if let known = places[tile.key] { tiles[known].pieces += pieces } else {
                places[tile.key] = tiles.count
                tiles.append(tile)
            }
        }
        for run in runs {
            if let home = home(run, levels) { put(run, home) }
            else { for piece in run { if let home = home([piece], levels) ?? middle([piece], levels[0]) { put([piece], home) } } }
        }
        return tiles
    }

    /// 0 to 1 across the world, east and south.
    private static func world(_ place: LaneDetailPiece.Place) -> (x: Double, y: Double) {
        let s = sin(min(85, max(-85, place.latitude)) * .pi / 180)
        return (place.longitude / 360 + 0.5, 0.5 - log((1 + s) / (1 - s)) / (4 * .pi))
    }

    private static func bounds(_ pieces: [LaneDetailPiece]) -> (minX: Double, minY: Double, maxX: Double, maxY: Double)? {
        var found: (minX: Double, minY: Double, maxX: Double, maxY: Double)?
        for piece in pieces {
            for place in piece.places {
                let p = world(place)
                guard let f = found else { found = (p.x, p.y, p.x, p.y); continue }
                found = (min(f.minX, p.x), min(f.minY, p.y), max(f.maxX, p.x), max(f.maxY, p.y))
            }
        }
        return found
    }

    private static func middle(_ pieces: [LaneDetailPiece], _ zoom: Int) -> (zoom: Int, x: Int, y: Int)? {
        bounds(pieces).map { box in
            let n = pow(2, Double(zoom))
            return (zoom, Int((box.minX + box.maxX) / 2 * n), Int((box.minY + box.maxY) / 2 * n))
        }
    }

    /// The smallest tile that holds all of them.
    private static func home(_ pieces: [LaneDetailPiece], _ levels: [Int]) -> (zoom: Int, x: Int, y: Int)? {
        guard let box = bounds(pieces) else { return nil }
        for zoom in levels {
            guard let at = middle(pieces, zoom) else { return nil }
            let n = pow(2, Double(zoom)), x = Double(at.x), y = Double(at.y)
            if box.minX * n >= x - margin, box.minY * n >= y - margin, box.maxX * n <= x + 1 + margin, box.maxY * n <= y + 1 + margin { return at }
        }
        return nil
    }

    /// Where the Standard style gets its lanes from. The name isn't documented, so it is read from the style itself.
    static func source(in style: Data) -> String? {
        guard let root = try? JSONSerialization.jsonObject(with: style) as? [String: Any] else { return nil }
        func search(_ style: [String: Any]) -> String? {
            let sources = style["sources"] as? [String: Any] ?? [:]
            for layer in style["layers"] as? [[String: Any]] ?? [] where (layer["source-layer"] as? String).map(layers.contains) == true {
                if let name = layer["source"] as? String, let source = sources[name] as? [String: Any], let url = source["url"] as? String, url.hasPrefix("mapbox://") { return url }
            }
            for part in style["imports"] as? [[String: Any]] ?? [] {
                if let data = part["data"] as? [String: Any], let url = search(data) { return url }
            }
            return nil
        }
        return search(root)
    }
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
