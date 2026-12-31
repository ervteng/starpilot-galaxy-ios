import Foundation
import CoreLocation
@_spi(Experimental) import MapboxMaps

/// Has the Standard style draw its lanes (`showHdRoads`), and reads the same lanes, with their heights, for the shared LaneDetail.
///
/// The Standard style doesn't give out its own shapes. So this adds the style's lane tiles to the map once more, as a layer too faint to see, and reads those.
/// Mapbox doesn't document these tiles, so it can fail. Then the painted road stays.
/// The setting has to be there when the style loads, as MapboxDriveView does. Set later, it was accepted on iOS and drew nothing. If the map doesn't take it, ADASMapDriver draws the lanes.
@MainActor
final class MapboxLaneDetail {
    enum State: String {
        case off, searching = "looking for the lane tiles", missing = "the style has no lane tiles", failed = "the lane tiles can't be read", unsorted = "the lanes came in an order this app doesn't know", waiting = "no lanes read yet", ready
    }
    static let id = "adas-lane-detail"

    private(set) var state = State.off
    /// The style draws the lanes itself, as far as the map's own setting tells.
    private(set) var isShown = false
    /// Lanes have been read here.
    var hasLanes: Bool { hasRead }
    /// The first thing that went wrong, for the debug screens. Never holds an address, a place or the token.
    private(set) var problem: String?
    /// The setting as the map gives it back.
    private(set) var setting = "not set"
    /// How many tiles near the car came in after the picture was held.
    private(set) var lateTiles = 0

    private weak var detail: LaneDetail?
    private var subscriptions = Set<AnyCancelable>()
    private var zooms = Set<Int>()
    private var reader = LaneDetailReader()
    private var isSorting = false
    private var hasRead = false
    private var isStyleReady = false
    private var applied: (isShown: Bool, color: String)?
    private var checkedAt = -Double.infinity
    /// A new number for every style and plane, so that an answer to an older question is dropped.
    private var round = 0

    // MARK: Where the tiles are

    private static var source: String?
    private static var search: Task<Void, Never>?
    private static var searchedAt = -Double.infinity
    private static var isMissing = false
    private static var searchProblem: String?

    /// The style names the tiles. It is read once, and again after a minute if that failed.
    private static func find(in map: MapboxMap, at now: Double) {
        guard source == nil, search == nil, !isMissing, now - searchedAt > 60 else { return }
        searchedAt = now
        // The loaded style may hold it already. Usually it only names the Standard style.
        source = LaneDetailTiles.source(in: Data(map.styleJSON.utf8))
        guard source == nil else { return }
        var url = URLComponents(string: "https://api.mapbox.com/styles/v1/mapbox/standard")
        url?.queryItems = [URLQueryItem(name: "access_token", value: MapboxOptions.accessToken)]
        guard let address = url?.url else { return }
        search = Task {
            do {
                let (data, status) = try await InternetHTTP.get(address)
                if status == 200 {
                    source = LaneDetailTiles.source(in: data)
                    isMissing = source == nil
                    searchProblem = isMissing ? "the style names no lane tiles, only " + LaneDetailTiles.names(in: data) : nil
                } else { searchProblem = "the style answered \(status)" }
            } catch { searchProblem = "the style didn't arrive (\((error as NSError).code))" }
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
        isStyleReady = true
        checkedAt = -Double.infinity
        setting = "not set"
        problem = nil
        hasRead = false
        reader = LaneDetailReader()
        round += 1
    }

    func stop(_ map: MapboxMap) {
        guard state != .off else { return }
        show(false, color: applied?.color ?? "", on: map, at: ADASStream.now)
        if map.layerExists(withId: Self.id) { try? map.removeLayer(withId: Self.id) }
        if map.sourceExists(withId: Self.id) { try? map.removeSource(withId: Self.id) }
        styleLoaded()
        state = .off
    }

    /// Call it for every frame. `color` is the road's.
    func update(_ map: MapboxMap, _ telemetry: ADASTelemetry, _ detail: LaneDetail, color: String, at now: Double, isHeld: Bool) {
        self.detail = detail
        let road = telemetry.tuning.road
        guard road != .painted else { return stop(map) }
        guard isStyleReady else { return }
        show(road == .automatic, color: color, on: map, at: now)
        if let plane = telemetry.plane, detail.plane != plane {
            detail.use(plane)
            reader = LaneDetailReader()
            round += 1
        }
        if !isHeld { lateTiles = 0 }
        Self.find(in: map, at: now)
        if let found = Self.searchProblem { note(found) }
        if let source = Self.source {
            if !map.sourceExists(withId: Self.id) { add(source, to: map) }
            readIfNeeded(map, telemetry, detail, at: now, isHeld: isHeld)
            if hasRead { state = .ready } else if state != .failed, state != .unsorted { state = .waiting }
        } else { state = Self.isMissing ? .missing : .searching }
    }

    private func note(_ text: String) { if problem == nil { problem = text } }

    /// The view gives the style the same setting when it loads. This makes sure: it asks the map what it has every second, and sets it only if that is something else.
    private func show(_ isOn: Bool, color: String, on map: MapboxMap, at now: Double) {
        defer { isShown = isOn && setting == "on" }
        let isNew = applied?.isShown != isOn || applied?.color != color
        guard isNew || now - checkedAt > 1 else { return }
        checkedAt = now
        let id = Self.importID(of: map)
        if read(map, id) ?? false == isOn {
            applied = (isOn, color)
            return
        }
        do {
            if !color.isEmpty { try map.setStyleImportConfigProperty(for: id, config: "colorHdRoads", value: color) }
        } catch { note("the lane colour was refused") }
        do {
            try map.setStyleImportConfigProperty(for: id, config: "showHdRoads", value: isOn)
            applied = (isOn, color)
        } catch { note("the lane setting was refused by \(id)") }
        if read(map, id) != isOn, isOn { note("the lane setting didn't stay") }
    }

    /// The Standard style is an import named "basemap", unless a style of someone's own calls it something else.
    private static func importID(of map: MapboxMap) -> String {
        let ids = map.styleImports.map(\.id)
        return ids.contains("basemap") ? "basemap" : ids.first ?? "basemap"
    }

    @discardableResult
    private func read(_ map: MapboxMap, _ id: String) -> Bool? {
        guard let value = try? map.getStyleImportConfigProperty(for: id, config: "showHdRoads").value else {
            setting = "unreadable"
            return nil
        }
        let isOn = (value as? Bool) ?? (value as? NSNumber)?.boolValue
        setting = isOn.map { $0 ? "on" : "off" } ?? "undefined"
        return isOn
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
                guard let id = event.tileId else { return self.reader.came(nil) }
                let tile = LaneDetailReader.Tile(zoom: Int(id.z), x: Int(id.x), y: Int(id.y))
                self.zooms.insert(tile.zoom)
                if self.detail?.has(tile: tile.key) != true { self.reader.came(tile) } // it can come back from memory
            }
        }.store(in: &subscriptions)
        do {
            try map.addSource(source)
            try map.addLayer(layer)
        } catch {
            state = .failed
            note("the lane tiles couldn't be added")
        }
    }

    // MARK: Reading

    private struct Tile: @unchecked Sendable { let key: String; let box: LaneDetail.Box; let features: [LaneDetail.Feature] }

    /// One reading of the lanes, in parts. The answers are kept as they came, and sorted in the background once all are there.
    private struct Reading: @unchecked Sendable {
        let round: Int, plane: ADASPlane, place: ADASPoint, began: Double
        var parts: [[QueriedSourceFeature]?]
        var asked = 0
        var isWhole: Bool { parts.count == 1 }
    }
    private var reading: Reading?
    private var number = 0
    /// Shapes and surfaces of the last reading, and how many shapes each tile had when it was read at once.
    private var size = (shapes: 0, surfaces: 0)
    private var pieces: [String: Int] = [:]
    /// Off when the parts together hold less than an answer to the whole question.
    private var canSplit = true
    /// Once, after parts that didn't fit together.
    private var isWholeNext = false

    private func readIfNeeded(_ map: MapboxMap, _ telemetry: ADASTelemetry, _ detail: LaneDetail, at now: Double, isHeld: Bool) {
        if let open = reading, open.round != round || ADASStream.now - open.began > 5 { reading = nil }
        if reading == nil {
            guard !isSorting, let plane = detail.plane, let pose = telemetry.pose,
                  reader.wants(at: now, from: pose, on: plane, known: detail.tileKeys, isPatient: hasRead && isShown && !isHeld) else { return }
            reader.ask(at: now, from: pose, on: plane)
            // At first, and for a picture, all at once: nothing moves on screen yet.
            let parts = canSplit && !isWholeNext && hasRead && !isHeld ? LaneDetailParts.count(shapes: size.shapes * 5 / 4, surfaces: size.surfaces) : 1
            reading = Reading(round: round, plane: plane, place: pose.point, began: ADASStream.now, parts: Array(repeating: nil, count: parts))
            number += 1
            isWholeNext = false
        }
        guard let open = reading, open.asked < open.parts.count else { return } // one part for each frame
        ask(map, part: open.asked, of: open.parts.count, isHeld: isHeld)
        reading?.asked += 1
    }

    private func ask(_ map: MapboxMap, part: Int, of count: Int, isHeld: Bool) {
        let this = number
#if DEBUG
        let began = ADASStream.now
#endif
        map.querySourceFeatures(for: Self.id, options: SourceQueryOptions(sourceLayerIds: LaneDetailTiles.layers, filter: count > 1 ? LaneDetailParts.filter(part, of: count) : LaneDetailParts.whole)) { [weak self] result in
            MainActor.assumeIsolated {
                guard let self, self.number == this, self.reading != nil else { return }
                guard case .success(let features) = result else {
                    self.reading = nil
                    if count > 1 { self.canSplit = false }
                    if !self.hasRead { self.state = .failed; self.note("the map refused to read the lane tiles") }
                    return
                }
#if DEBUG
                let now = ADASStream.now
                ADASStream.shared.timing?.note(.lanesCame, from: now, to: now)
                ADASStream.shared.timing?.addLanes(wait: now - began, shapes: features.count)
#endif
                self.reading?.parts[part] = features
                if let all = self.reading, all.parts.allSatisfy({ $0 != nil }) {
                    self.reading = nil
                    self.sort(all, isHeld: isHeld)
                }
            }
        }
    }

    private func sort(_ all: Reading, isHeld: Bool) {
        guard let known = detail?.tileKeys else { return }
        let zooms = zooms, plane = all.plane
        isSorting = true
        // Thousands of shapes, so not on the main thread.
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let parts = all.parts.map { ($0 ?? []).compactMap(Self.piece) }, came = all.parts.reduce(0) { $0 + ($1?.count ?? 0) }
            let joined = LaneDetailParts.join(parts), pieces = (joined ?? []).filter(LaneDetailParts.uses), sorted = LaneDetailTiles.split(pieces, zooms: zooms)
            let surfaces = pieces.filter { $0.layer == "hd_road_polygon" }.count, isUnsorted = sorted.isEmpty && surfaces > 0
            let counts = Dictionary(sorted.map { ($0.key, $0.pieces.count) }) { a, _ in a }
            let tiles = sorted.filter { !known.contains($0.key) }
                .map { Tile(key: $0.key, box: $0.box(on: plane), features: $0.features(on: plane)) }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.isSorting = false
#if DEBUG
                    ADASStream.shared.timing?.addRead(whole: ADASStream.now - all.began)
#endif
                    guard all.round == self.round, let detail = self.detail, detail.plane == plane else { return }
                    if isUnsorted, !self.hasRead { self.state = .unsorted; self.note("\(pieces.count) lane pieces in an unknown order") }
                    guard joined != nil else {
                        self.isWholeNext = true
                        return self.reader.came(nil)
                    }
                    if came > 0, pieces.isEmpty { self.note("\(came) lane pieces without a layer name") }
                    if all.isWhole {
                        self.pieces = counts
                    } else if surfaces == 0 || counts.contains(where: { key, count in self.pieces[key].map { Double(count) < 0.9 * Double($0) } ?? false }) {
                        // The parts miss something, so nothing from them is used.
                        self.canSplit = false
                        self.reader.came(nil)
                        return self.note("the lanes can't be read in parts")
                    }
                    self.size = (pieces.count, surfaces)
                    self.take(tiles, into: detail, near: all.place, isHeld: isHeld)
                }
            }
        }
    }

    private func take(_ tiles: [Tile], into detail: LaneDetail, near place: ADASPoint, isHeld: Bool) {
        ADASStream.shared.timed(.tiles) { detail.add(tiles.map { ($0.key, $0.box, $0.features) }) }
        if detail.tileCount > 0 { hasRead = true }
        reader.answered(known: detail.tileKeys)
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
