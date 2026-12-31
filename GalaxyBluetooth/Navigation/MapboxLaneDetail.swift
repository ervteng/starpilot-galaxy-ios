import Foundation
import CoreLocation
@_spi(Experimental) import MapboxMaps

/// Turns on Mapbox's own lanes on one map, and reads their lines, surfaces and heights for the shared LaneDetail.
///
/// The Standard style doesn't give out its own shapes. So this adds the style's lane tiles to the map once more, as a layer too faint to see, and reads those.
/// The lanes are shown only once they can be read: some are on raised roads, and without the heights our car would be under them.
/// Mapbox doesn't document these tiles. Everything here can fail, and then the painted road stays.
@MainActor
final class MapboxLaneDetail {
    enum State: String {
        case off, searching = "looking for the lane tiles", missing = "the style has no lane tiles", failed = "the lane tiles can't be read", unsorted = "the lanes came in an order this app doesn't know", waiting = "no lanes read yet", ready
    }
    static let id = "adas-lane-detail"

    private(set) var state = State.off
    /// Mapbox draws its lanes on this map now.
    private(set) var isShown = false
    /// How many tiles near the car came in after the picture was held.
    private(set) var lateTiles = 0

    private weak var detail: LaneDetail?
    private var subscriptions = Set<AnyCancelable>()
    private var zooms = Set<Int>()
    private var isStale = true
    private var isReading = false
    private var hasRead = false
    private var readAt = -Double.infinity
    private var readFrom: ADASPoint?
    private var applied: (isShown: Bool, color: String)?
    /// A new number for every style and plane, so that an answer to an older question is dropped.
    private var round = 0

    // MARK: Where the tiles are

    private static var source: String?
    private static var search: Task<Void, Never>?
    private static var searchedAt = -Double.infinity
    private static var isMissing = false

    /// The style names the tiles. It is read once, and again after a minute if that failed.
    private static func find(at now: Double) {
        guard source == nil, search == nil, !isMissing, now - searchedAt > 60 else { return }
        searchedAt = now
        var url = URLComponents(string: "https://api.mapbox.com/styles/v1/mapbox/standard")
        url?.queryItems = [URLQueryItem(name: "access_token", value: MapboxOptions.accessToken)]
        guard let address = url?.url else { return }
        search = Task {
            if let (data, status) = try? await InternetHTTP.get(address), status == 200 {
                source = LaneDetailTiles.source(in: data)
                isMissing = source == nil
            }
            search = nil
        }
    }

    // MARK: On the map

    /// The style loaded again and lost everything that was added to it.
    func styleLoaded() {
        subscriptions.removeAll()
        zooms = []
        applied = nil
        isShown = false
        hasRead = false
        isStale = true
        round += 1
    }

    func stop(_ map: MapboxMap) {
        guard state != .off else { return }
        show(false, color: applied?.color ?? "", on: map)
        if map.layerExists(withId: Self.id) { try? map.removeLayer(withId: Self.id) }
        if map.sourceExists(withId: Self.id) { try? map.removeSource(withId: Self.id) }
        styleLoaded()
        state = .off
    }

    /// Call it for every frame. `color` is the road's.
    func update(_ map: MapboxMap, _ telemetry: ADASTelemetry, _ detail: LaneDetail, color: String, at now: Double, isHeld: Bool) {
        self.detail = detail
        let road = telemetry.tuning.road
        guard road != .painted, map.isStyleLoaded else { return stop(map) }
        if let plane = telemetry.plane, detail.plane != plane {
            detail.use(plane)
            isStale = true
            round += 1
        }
        if !isHeld { lateTiles = 0 }
        Self.find(at: now)
        if let source = Self.source {
            if !map.sourceExists(withId: Self.id) { add(source, to: map) }
            readIfNeeded(map, telemetry, detail, at: now, isHeld: isHeld)
            if hasRead { state = .ready } else if state != .failed, state != .unsorted { state = .waiting }
        } else { state = Self.isMissing ? .missing : .searching }
        show(hasRead || road == .detail, color: color, on: map)
    }

    private func show(_ isOn: Bool, color: String, on map: MapboxMap) {
        guard applied?.isShown != isOn || applied?.color != color else { return }
        applied = (isOn, color)
        isShown = isOn
        if !color.isEmpty { try? map.setStyleImportConfigProperty(for: "basemap", config: "colorHdRoads", value: color) }
        try? map.setStyleImportConfigProperty(for: "basemap", config: "showHdRoads", value: isOn)
    }

    private func add(_ url: String, to map: MapboxMap) {
        var source = VectorSource(id: Self.id)
        source.url = url
        // The map loads tiles only for a layer that it draws, so this one is drawn, at one part in 250.
        var layer = FillLayer(id: Self.id, source: Self.id)
        layer.sourceLayer = "hd_road_polygon"
        layer.slot = .bottom
        layer.minZoom = 15
        layer.fillColor = .constant(StyleColor(rawValue: ADASMapDriver.roadColor))
        layer.fillOpacity = .constant(0.004)
        layer.fillAntialias = .constant(false)
        map.onSourceDataLoaded.observe { [weak self] event in
            MainActor.assumeIsolated {
                guard let self, event.sourceId == Self.id else { return }
                self.isStale = true
                if let tile = event.tileId { self.zooms.insert(Int(tile.z)) }
            }
        }.store(in: &subscriptions)
        do {
            try map.addSource(source)
            try map.addLayer(layer)
        } catch { state = .failed }
    }

    // MARK: Reading

    private struct Found: @unchecked Sendable { let features: [QueriedSourceFeature] }
    private struct Tile: @unchecked Sendable { let key: String; let box: LaneDetail.Box; let features: [LaneDetail.Feature] }

    private func readIfNeeded(_ map: MapboxMap, _ telemetry: ADASTelemetry, _ detail: LaneDetail, at now: Double, isHeld: Bool) {
        guard !isReading, now - readAt > 0.7, let plane = detail.plane, let place = telemetry.pose?.point else { return }
        // Tiles can also come from memory, which says nothing.
        guard isStale || now - readAt > 5 || readFrom.map({ $0.distance(to: place) > 40 }) ?? true else { return }
        isReading = true
        isStale = false
        readAt = now
        readFrom = place
        let zooms = zooms, known = detail.tileKeys, asked = round
        map.querySourceFeatures(for: Self.id, options: SourceQueryOptions(sourceLayerIds: LaneDetailTiles.layers, filter: ["all"])) { [weak self] result in
            guard case .success(let features) = result else {
                MainActor.assumeIsolated {
                    self?.isReading = false
                    if self?.hasRead == false { self?.state = .failed }
                }
                return
            }
            let found = Found(features: features)
            // Thousands of shapes, so not on the main thread.
            DispatchQueue.global(qos: .userInitiated).async {
                let pieces = found.features.compactMap(Self.piece), sorted = LaneDetailTiles.split(pieces, zooms: zooms)
                let isUnsorted = sorted.isEmpty && pieces.contains { $0.layer == "hd_road_polygon" }
                let tiles = sorted.filter { !known.contains($0.key) }
                    .map { Tile(key: $0.key, box: $0.box(on: plane), features: $0.features(on: plane)) }
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        guard let self else { return }
                        self.isReading = false
                        guard asked == self.round, let detail = self.detail, detail.plane == plane else { return }
                        if isUnsorted, !self.hasRead { self.state = .unsorted }
                        self.take(tiles, into: detail, near: place, isHeld: isHeld)
                    }
                }
            }
        }
    }

    private func take(_ tiles: [Tile], into detail: LaneDetail, near place: ADASPoint, isHeld: Bool) {
        for tile in tiles { detail.add(tile: tile.key, bounds: tile.box, features: tile.features) }
        if detail.tileCount > 0 { hasRead = true }
        if state == .failed { state = .waiting } // it answers after all
        if isHeld { lateTiles += tiles.filter { $0.box.contains(place.x, place.y, margin: 30) && detail.tileKeys.contains($0.key) }.count }
    }

    private nonisolated static func piece(_ found: QueriedSourceFeature) -> LaneDetailPiece? {
        let feature = found.queriedFeature.feature
        guard let layer = found.queriedFeature.sourceLayer, let geometry = feature.geometry else { return nil }
        func line(_ line: [CLLocationCoordinate2D]) -> [LaneDetailPiece.Place] { line.map { .init(longitude: $0.longitude, latitude: $0.latitude) } }
        let shape: LaneDetailPiece.Shape
        switch geometry {
        case .point(let point): shape = .point(.init(longitude: point.coordinates.longitude, latitude: point.coordinates.latitude))
        case .lineString(let lines): shape = .lines([line(lines.coordinates)])
        case .multiLineString(let lines): shape = .lines(lines.coordinates.map(line))
        case .polygon(let polygon): shape = .polygons([polygon.coordinates.map(line)])
        case .multiPolygon(let polygons): shape = .polygons(polygons.coordinates.map { $0.map(line) })
        default: return nil
        }
        var values: [String: Any] = [:]
        for (key, value) in feature.properties ?? [:] where LaneDetailTiles.keys.contains(key) {
            switch value {
            case .string(let text)?: values[key] = text
            case .number(let number)?: values[key] = number
            default: break
            }
        }
        return LaneDetailPiece(layer: layer, properties: values, shape: shape)
    }
}
