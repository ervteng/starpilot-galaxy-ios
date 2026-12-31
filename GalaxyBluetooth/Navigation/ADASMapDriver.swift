import SwiftUI
import CoreLocation
@_spi(Experimental) import MapboxMaps // for the car models and for line widths in metres

/// Draws the overlay on one Mapbox map and moves its camera, once for every frame of that screen.
///
/// The sources and layers are added here and not in the SwiftUI map content, because rebuilding that content for every frame would be too slow.
/// Everything is in real metres on the ground: filled shapes for the road, path and lane lines, and models for the cars.
@MainActor
final class ADASMapDriver: ObservableObject {
    struct Screen: Equatable {
        var size = CGSize.zero
        /// Puts the car where it belongs on screen.
        var padding = UIEdgeInsets.zero
        var zoomFactor = 1.0
        var zoomAdjustment = 0.0
        var distanceToTurn = 0.0
        /// The Standard style's own road colour and brightness, so that the paint matches. Nil where our paint wouldn't fit the map.
        var roadColor: String?
        var brightness = 0.4
        /// The height that sets the scale, when cards cover part of the map. 0 for all of it.
        var openHeight = 0.0
        /// The route being guided, and its colour.
        var route: [RoutePoint] = []
        var routeColor = UIColor.systemPurple
    }

    static let roadColor = "#B9BFD4"
    private enum ID {
        static let road = "adas-road-source", path = "adas-path-source", models = "adas-leads-source", blocks = "adas-blocks-source", labels = "adas-labels-source", raised = "adas-raised-source", lanes = "adas-lanes-source", guide = "adas-route-source"
        static let roadLayer = "adas-road", marks = "adas-marks", ground = "adas-ground", modelLayer = "adas-cars", blockLayer = "adas-car-blocks", label = "adas-labels", guideLayer = "adas-route", raisedGuide = "adas-route-raised"
        static let lanesLayer = "adas-lanes", laneMarks = "adas-lane-marks", ownLanes = "adas-own-lanes", ownLaneMarks = "adas-own-lane-marks"
        static let route = "galaxy-selected-route"
        /// The map draws each place only once for a whole layer of lifted shapes, so shapes that lie on one another get a layer each, from the bottom up.
        static let raisedLayers = (0..<ADASShape.tiers).map { "adas-raised-\($0)" }
        static let sources = [road, path, models, blocks, labels, raised, guide, lanes]
    }

    /// The car files in Models. tools/pack_car_models.py makes them, and says how to swap one.
    private enum Car: String, CaseIterable { case own = "own-car", ownBraking = "own-car-braking", other = "other-car" }

    let stream = ADASStream.shared
    private weak var map: MapboxMap?
    private var subscriptions = Set<AnyCancelable>()
    private var painter = ADASRoadPainter()
    private let lanes = MapboxLaneDetail()
    private var lift = ADASLift()
    private var profile: (ground: Double, ahead: [Double])?
    private var profiledAt = -Double.infinity
    private var offDetailSince: Double?
    private var isDrawnRaised = false
    private var route: (points: [RoutePoint], plane: ADASPlane, line: ADASRoute?)?
    private var guideColor: UIColor?
    private(set) var isRouteDrawn = false
    private var last: Double?
    private var zoom: Double?
    private var isDrawn = false
    private var isRoadPainted = false
    private var hasModels = false
    /// Our own car has sources of its own, one for each version, and how those are drawn now.
    private var hasOwnModel = false
    private var ownDrawn: (lit: Car?, height: Double)?
    /// Sources that hold something on this map. An empty one isn't sent again: every update makes Mapbox read and prepare that source anew.
    private var filled = Set<String>()
    private var distanceText: (value: Double, unit: UnitLength, text: String)?
#if DEBUG
    private var heldFrames = 0
    private var heldTiles = 0
    private var viewed = (distance: 0.0, tilt: 0.0)
    private var shownSize: CGSize?
#endif
    private var hadRoute = false
    private var checkedRoute = 0.0
    private(set) var framesPerSecond = 0.0
    /// Which road is under the car, for the debug screens and pictures.
    var road: String { !stream.telemetry.areLanesOnMap || !isOnDetail ? (isRoadPainted ? "painted" : "plain") : lanes.isShown ? "lane detail" : "lane detail, drawn by the app" }
    /// The lane setting as the map gives it back, what went wrong first, and the zoom. Mapbox draws lanes from zoom 16.
    var laneSetting: String { lanes.setting }
    var laneProblem: String? { lanes.problem }
    var cameraZoom: Double { map.map { Double($0.cameraState.zoom) } ?? 0 }
    var laneDetailState: String { lanes.state.rawValue }
    var lateLaneTiles: Int { lanes.lateTiles }
    var roadHeight: Double { lift.ground }
    /// There is lane detail where the car is.
    private var isOnDetail = false
    private var drawing: LaneDetail.Drawing?
    private var drewAt: (place: ADASPoint, heading: Double, tiles: Set<String>, plane: ADASPlane)?
    private(set) var isPathDrawn = false

#if DEBUG
    /// What is wrong with the picture as it stands, for the capture tool: our car cut off by the edge, or not on a road, or a hole in the road under the path.
    func inspect() -> (isCarWhole: Bool, isCarOnRoad: Bool, gapAhead: Double?, carsOffRoad: Int)? {
        let telemetry = stream.telemetry
        guard let map, let size = shownSize, let pose = telemetry.drawn, let plane = telemetry.plane, let path = telemetry.smoothed?.path else { return nil }
        let isWhole = [(2.4, 1.0), (2.4, -1.0), (-2.6, 1.0), (-2.6, -1.0)].allSatisfy { corner in
            // The map only knows places on the ground. A raised one looks the same as a place further on along the same line of sight.
            let high = viewed.distance * cos(viewed.tilt) + lift.ground, share = high / max(1, high - lift.ground), back = viewed.distance * sin(viewed.tilt)
            let place = plane.coordinate(pose.place(ahead: (ADASCarBody.ownMiddle + corner.0 + back) * share - back, left: corner.1 * share))
            let point = map.point(for: CLLocationCoordinate2D(latitude: place.latitude, longitude: place.longitude)) // -1, -1 when it is off the screen
            return point.x >= 0 && point.y >= 0 && point.x <= size.width && point.y <= size.height
        }
        guard isRoadPainted || drawing != nil else { return (isWhole, isOnDetail && telemetry.areLanesOnMap, nil, 0) }
        func covers(_ p: ADASPoint) -> Bool { drawing?.covers(p) ?? painter.covers(p) }
        let reach = min(25, telemetry.smoothed?.reach ?? 0)
        let gap = stride(from: 0.0, through: reach, by: 2.5).first { !covers(pose.place(ahead: $0, left: ADASMath.at(ADASFrame.pathX, path, $0))) }
        let off = telemetry.smoothed?.cars.filter { $0.opacity > 0.5 && $0.distance < 50 && !covers(pose.place(ahead: $0.distance + ADASTelemetry.bumper + 2.4, left: $0.left)) }.count ?? 0
        return (isWhole, covers(pose.point), gap, off)
    }

    private var eye: ADASEye?
    /// How many metres of the path show, of the first 40. A road above can hide it.
    func pathShown() -> Double? {
        let telemetry = stream.telemetry
        guard let eye, let pose = telemetry.drawn, let smoothed = telemetry.smoothed else { return nil }
        return 2.5 * Double(stride(from: 2.5, through: min(40, smoothed.reach), by: 2.5).filter { x in
            !stands || !stream.laneDetail.isHidden(pose.place(ahead: x, left: ADASMath.at(ADASFrame.pathX, smoothed.path, x)), z: lift.at(x) + 0.15, from: eye)
        }.count)
    }

    /// Cars that stand: metres ahead and to the left, how they are drawn, and what the lanes say about their place.
    func standingCars() -> [[String: Any]] {
        (stream.telemetry.smoothed?.cars ?? []).filter { $0.opacity > 0.5 && $0.lead < 0.5 && $0.isParked }.map {
            ["ahead": $0.distance.rounded(), "left": ($0.left * 10).rounded() / 10, "drawn": $0.isOncoming ? "towards us" : "our way", "lanes": $0.lanesNote]
        }
    }

    /// Metres from the lead to the middle of the nearest lane on the map: with the bearing from GPS alone, and as drawn. It may really drive off-centre.
    func leadFromLane() -> [Double]? {
        let telemetry = stream.telemetry
        guard isOnDetail, let pose = telemetry.drawn, let frame = telemetry.frame, let lead = telemetry.smoothed?.cars.first(where: { $0.lead > 0.5 }) else { return nil }
        func off(_ h: Double) -> Double? {
            let from = DrivePose(x: pose.x, y: pose.y, h: h), place = from.place(ahead: lead.distance + ADASTelemetry.bumper + 2.4, left: lead.left)
            let cut = stream.laneDetail.cut(at: DrivePose(x: place.x, y: place.y, h: h), side: frame.side, drawn: 0, allowed: nil)
            return cut?.centres.map(abs).min().map { ($0 * 10).rounded() / 10 }
        }
        guard let before = off(pose.h - telemetry.laneTurn), let after = off(pose.h) else { return nil }
        return [before, after]
    }
#endif

    /// Everything off this map again. The camera goes back to the app.
    func stop() {
        if let map, isReady(map) { clear(map) }
        if let map { lanes.stop(map) }
        stream.telemetry.laneDetail = nil
        isOnDetail = false
        offDetailSince = nil
        lift = ADASLift()
        profile = nil
        last = nil
        zoom = nil
    }

    func frame(on next: MapboxMap?, at now: Double, fix: CLLocation?, screen: Screen) {
        guard let next else { return }
#if DEBUG
        let began = ADASStream.now
        defer { stream.timing?.addFrame(from: began, to: ADASStream.now) }
#endif
        attach(next)
        stream.timed(.lanes) { readLanes(next, at: now, color: screen.roadColor) }
#if DEBUG
        shownSize = screen.size
        // Held for a picture: a few more frames of the same moment, then none, so that the map can finish loading and come to rest.
        heldFrames = stream.isHeld ? heldFrames + 1 : 0
        if stream.isHeld, stream.laneDetail.tileCount != heldTiles { heldFrames = 0 } // lanes that came late still count
        heldTiles = stream.laneDetail.tileCount
        if heldFrames > 30 { return }
#endif
        let now = stream.willDraw(at: now, fix: fix)
        let telemetry = stream.telemetry, dt = last.map { min(0.1, max(0, now - $0)) } ?? 0
        if dt > 0 { framesPerSecond += (1 / dt - framesPerSecond) * 0.05 }
        last = now
        stream.timed(.position) { telemetry.step(to: now) }
        guard let pose = telemetry.drawn, let plane = telemetry.plane, screen.size.height > 0 else { return }
#if DEBUG
        stream.timing?.addStep(pose, speed: telemetry.filter.speed, at: now)
#endif
        stream.timed(.height) { climb(telemetry, pose: pose, at: now, dt: dt) }

        // The app's own zoom for this speed, moved in, and eased over 2 s.
        let speed = telemetry.smoothed?.speed ?? telemetry.filter.speed
        let wide = 0.65 * min(1, speed / 10) * (screen.distanceToTurn > 0 ? min(1, screen.distanceToTurn / 180) : 1)
        let wanted = 18 - 0.8 * log2(NavigationMapMotion.cameraDistance(speed: speed, distanceToTurn: screen.distanceToTurn) / 1200) - wide
        let eased = zoom.map { $0 + (wanted - $0) * (1 - exp(-dt / 2)) } ?? wanted
        zoom = eased
        let shown = eased + telemetry.tuning.cameraCloser + screen.zoomAdjustment - log2(screen.zoomFactor)
        // Small screens show the same stretch of road as large ones.
        let flat = shown + log2((screen.openHeight > 0 ? screen.openHeight : Double(screen.size.height)) / 240)
        // On a raised road the camera is raised too. Mapbox's camera looks at the ground, so it looks further ahead from further away.
        let distance = ADASOverlayGeometry.Scale(latitude: plane.latitude, zoom: flat, pitch: telemetry.tuning.cameraPitch, height: Double(screen.size.height)).camera
        let view = lift.camera(distance: distance, pitch: telemetry.tuning.cameraPitch)
        let place = plane.coordinate(pose.place(ahead: view.ahead, left: 0))
#if DEBUG
        viewed = (distance, telemetry.tuning.cameraPitch * .pi / 180)
#endif
        let camera = CameraOptions(center: CLLocationCoordinate2D(latitude: place.latitude, longitude: place.longitude), padding: screen.padding,
                                   zoom: CGFloat(flat + view.zoom), bearing: degrees(pose.h), pitch: CGFloat(telemetry.tuning.cameraPitch))
        stream.timed(.camera) { next.setCamera(to: camera) }
        guard isReady(next) else { return }
        arrange(next, at: now)
        draw(next, telemetry, pose: pose, plane: plane, zoom: shown, screen: screen, dt: dt)
    }

    private func degrees(_ radians: Double) -> Double { (radians * 180 / .pi).truncatingRemainder(dividingBy: 360) + (radians < 0 ? 360 : 0) }

    // MARK: Mapbox's lanes

    private func readLanes(_ map: MapboxMap, at now: Double, color: String?) {
#if DEBUG
        let isHeld = stream.isHeld
#else
        let isHeld = false
#endif
        // Only the standard map has them.
        if let color { lanes.update(map, stream.telemetry, stream.laneDetail, color: color, at: now, isHeld: isHeld) } else { lanes.stop(map) }
        stream.telemetry.laneDetail = lanes.hasLanes ? stream.laneDetail : nil
    }

    /// Whether the car is on Mapbox's lanes, and how high that road is.
    private func climb(_ telemetry: ADASTelemetry, pose: DrivePose, at now: Double, dt: Double) {
        let detail = stream.laneDetail
        if lanes.hasLanes, detail.isHere { offDetailSince = nil } else if offDetailSince == nil { offDetailSince = now }
        // A short gap between tiles is no reason to paint a road there, or to come down.
        isOnDetail = lanes.hasLanes && (detail.isHere || (isOnDetail && offDetailSince.map { now - $0 < 1 } ?? true))
        var jumps = false
#if DEBUG
        jumps = stream.isHeld
#endif
        if jumps || abs(now - profiledAt) >= 0.1 {
            profiledAt = now
            // Our own lanes are drawn flat, so everything stays on the ground. Mapbox draws raised roads in the air.
            profile = isOnDetail && lanes.isShown ? detail.profile(at: pose, path: telemetry.smoothed?.path ?? [Double](repeating: 0, count: ADASFrame.pathX.count)) : nil
        }
        lift.step(to: profile, dt: dt, jumps: jumps)
    }

    // MARK: Drawing

    /// Where Mapbox draws raised roads, everything on the ground is lifted a hand's width, so that a bridge above hides it, as it hides the cars.
    private var stands: Bool { lanes.isShown && raises == .fills }

    private func draw(_ map: MapboxMap, _ telemetry: ADASTelemetry, pose: DrivePose, plane: ADASPlane, zoom: Double, screen: Screen, dt: Double) {
        func ring(_ points: [ADASPoint]) -> Geometry {
            var corners = points.map { point in
                let place = plane.coordinate(point)
                return CLLocationCoordinate2D(latitude: place.latitude, longitude: place.longitude)
            }
            if let first = corners.first { corners.append(first) }
            return .polygon(Polygon([corners]))
        }
        func feature(_ shape: ADASShape) -> Feature {
            var feature = Feature(geometry: ring(shape.ring))
            feature.properties = ["kind": .string(shape.kind.rawValue), "opacity": .number(shape.opacity)]
            if let color = shape.color { feature.properties?["color"] = .string(color.css) }
            if let height = shape.height { feature.properties?["z"] = .number(height); feature.properties?["tier"] = .number(Double(shape.tier)) }
            return feature
        }
        stream.timed(.road) { drawRoad(map, telemetry, pose: pose, plane: plane, screen: screen, dt: dt, feature: feature) }
        let scale = ADASOverlayGeometry.Scale(latitude: plane.coordinate(pose.point).latitude, zoom: zoom, pitch: telemetry.tuning.cameraPitch, height: 240)
        stream.timed(.route) { guide(map, pose: pose, plane: plane, screen: screen, eye: scale.eye(behind: pose, on: lift.ground)) }
#if DEBUG
        eye = scale.eye(behind: pose, on: lift.ground)
#endif
        let geometry = stream.timed(.shapes) { ADASOverlayGeometry(telemetry, scale: scale, lift: lift, stands: stands, roads: stands ? stream.laneDetail : nil) }
        stream.timed(.sending) { send(geometry, to: map, telemetry, pose: pose, plane: plane, screen: screen, ring: ring, feature: feature) }
        isDrawn = true
    }

    private func drawRoad(_ map: MapboxMap, _ telemetry: ADASTelemetry, pose: DrivePose, plane: ADASPlane, screen: Screen, dt: Double, feature: (ADASShape) -> Feature) {
        // The painted road goes only once real lanes are on the map.
        telemetry.areLanesOnMap = screen.roadColor != nil && isOnDetail && (lanes.isShown || drawLanes(map, telemetry, pose: pose, plane: plane, screen: screen))
        if !telemetry.areLanesOnMap || lanes.isShown { clearLanes(map) }
        // The road is fixed to the ground, so it is sent again only when something about it changed.
        if let color = screen.roadColor, !telemetry.areLanesOnMap {
            if let shapes = painter.paint(ADASRoadSurface(telemetry), at: pose.point, dt: dt) {
                set(map, ID.road, shapes.map(feature))
                isRoadPainted = !shapes.isEmpty
            }
            if isRoadPainted, paint != Paint(color: color, brightness: screen.brightness) {
                paint = Paint(color: color, brightness: screen.brightness)
                try? map.updateLayer(withId: ID.roadLayer, type: FillLayer.self) { layer in
                    layer.fillColor = .constant(StyleColor(rawValue: color))
                    layer.fillEmissiveStrength = .constant(screen.brightness)
                }
                try? map.updateLayer(withId: ID.marks, type: FillLayer.self) { $0.fillEmissiveStrength = .constant(screen.brightness) }
            }
        } else if isRoadPainted {
            painter.reset()
            set(map, ID.road, [])
            isRoadPainted = false
        }
    }

    private func send(_ geometry: ADASOverlayGeometry, to map: MapboxMap, _ telemetry: ADASTelemetry, pose: DrivePose, plane: ADASPlane, screen: Screen,
                      ring: ([ADASPoint]) -> Geometry, feature: (ADASShape) -> Feature) {
        isPathDrawn = geometry.shapes.contains { $0.kind == .path }
        let isUp = lift.isRaised || stands
        set(map, ID.path, isUp ? [] : geometry.shapes.map(feature))
        if isUp || filled.contains(ID.raised) { set(map, ID.raised, isUp ? geometry.shapes.map { feature(raises == .blocks ? Self.solid($0, on: screen.roadColor) : $0) } : []) }
        if lift.isRaised != isDrawnRaised {
            isDrawnRaised = lift.isRaised
            try? map.updateLayer(withId: ID.label, type: SymbolLayer.self) { layer in
                layer.symbolZElevate = .constant(lift.isRaised)
                layer.symbolZOffset = .expression(Exp(.get) { "height" })
            }
        }
        var models: [Feature] = [], blocks: [Feature] = [], labels: [Feature] = []
        let usesModels = hasModels && telemetry.tuning.carStyle == .models
        func add(_ car: Car, _ place: DrivePose, _ color: ADASColor, tint: Double, size: Double, height: Double) {
            guard usesModels else {
                for layer in ADASCarBody.layers(at: place, color: color, rise: size, brakes: car == .ownBraking) {
                    var block = Feature(geometry: ring(layer.ring))
                    block.properties = ["base": .number(height + layer.base), "top": .number(height + layer.top), "color": .string(layer.color.css)]
                    blocks.append(block)
                }
                return
            }
            let middle = plane.coordinate(place.point)
            var model = Feature(geometry: .point(Point(CLLocationCoordinate2D(latitude: middle.latitude, longitude: middle.longitude))))
            model.properties = ["model": .string(car.rawValue), "color": .string(color.css), "tint": .number(tint), "lift": .array([.number(0), .number(0), .number(height)]),
                                "rotation": .array([.number(0), .number(0), .number(degrees(place.h))]), "scale": .array([.number(size), .number(size), .number(size)])]
            models.append(model)
        }
        for car in geometry.cars {
            add(.other, DrivePose(x: car.place.x, y: car.place.y, h: car.heading), car.color, tint: car.tint, size: car.size, height: car.height)
            guard let distance = car.distance else { continue }
            let above = plane.coordinate(car.place)
            var label = Feature(geometry: .point(Point(CLLocationCoordinate2D(latitude: above.latitude, longitude: above.longitude))))
            label.properties = ["text": .string(text(distance)), "height": .number(car.height)]
            labels.append(label)
        }
        let middle = pose.place(ahead: ADASCarBody.ownMiddle, left: 0), own = DrivePose(x: middle.x, y: middle.y, h: pose.h)
        if hasOwnModel { move(map, to: own, plane: plane, lit: usesModels ? geometry.brakeLights ? .ownBraking : .own : nil) }
        if !usesModels || !hasOwnModel { add(geometry.brakeLights ? .ownBraking : .own, own, ADASOverlayGeometry.white, tint: 0, size: 1, height: lift.ground) }
        // The other version stays on the map, too small to see inside the car, so that it is loaded and ready when the lights change.
        if usesModels, !hasOwnModel { add(geometry.brakeLights ? .own : .ownBraking, own, ADASOverlayGeometry.white, tint: 0, size: 0.001, height: lift.ground + 0.5) }
        set(map, ID.models, models)
        set(map, ID.blocks, blocks)
        set(map, ID.labels, labels)
    }

    /// Our own car, in the same moment as the camera.
    ///
    /// The other shapes are GeoJSON, which Mapbox reads on another thread and shows a frame or more later, not always the same number. The camera is there at once,
    /// so a car sent that way shakes along the road by a frame's drive, half a metre on a freeway. A model source is set like the camera, and Mapbox's own location marker uses one too.
    private func move(_ map: MapboxMap, to place: DrivePose, plane: ADASPlane, lit: Car?) {
        let spot = plane.coordinate(place.point)
        for car in [Car.own, .ownBraking] {
            guard let file = Bundle.main.url(forResource: car.rawValue, withExtension: "glb") else { continue }
            try? map.setSourceProperty(for: Self.source(of: car), property: "models", value: [car.rawValue: [
                "uri": file.absoluteString, "position": [spot.longitude, spot.latitude], "orientation": [0, 0, degrees(place.h)],
            ] as [String: Any]])
        }
        if let ownDrawn, ownDrawn.lit == lit, abs(ownDrawn.height - lift.ground) < 0.005 { return }
        ownDrawn = (lit, lift.ground)
        for car in [Car.own, .ownBraking] {
            // The other version stays on the map, too small to see, so that it is loaded and ready when the lights change.
            let size = car == lit ? 1 : 0.001
            try? map.updateLayer(withId: Self.source(of: car), type: ModelLayer.self) { layer in
                layer.modelScale = .constant([size, size, size])
                layer.modelTranslation = .constant([0, 0, lift.ground + (car == lit ? 0 : 0.5)])
            }
        }
    }
    /// Its layer has the same name.
    private static func source(of car: Car) -> String { "adas-" + car.rawValue }

    /// Mapbox's lanes, drawn by us. Fixed to the ground, so sent again only after new tiles, 25 m or a turn. True when they are on the map and under the car.
    private func drawLanes(_ map: MapboxMap, _ telemetry: ADASTelemetry, pose: DrivePose, plane: ADASPlane, screen: Screen) -> Bool {
        let detail = stream.laneDetail, tiles = detail.tileKeys
        guard map.layerExists(withId: ID.ownLanes), let color = screen.roadColor else { return false }
        if let last = drewAt, last.plane == plane, last.tiles == tiles, last.place.distance(to: pose.point) < 25, abs(ADASMath.turn(last.heading, pose.h)) < 0.4 { return drawing != nil }
        let next = detail.drawing(around: pose, path: telemetry.smoothed?.path ?? [Double](repeating: 0, count: ADASFrame.pathX.count))
        drewAt = (pose.point, pose.h, tiles, plane)
        guard next.covers(pose.point) || drawing != nil, !next.isEmpty else { drawing = nil; return false }
        func ring(_ points: [ADASPoint]) -> [CLLocationCoordinate2D] {
            (points + points.prefix(1)).map { let place = plane.coordinate($0); return CLLocationCoordinate2D(latitude: place.latitude, longitude: place.longitude) }
        }
        func feature(_ level: String, _ polygons: [[[ADASPoint]]], _ color: String?) -> Feature? {
            guard !polygons.isEmpty else { return nil }
            let coordinates: [[[CLLocationCoordinate2D]]] = polygons.map { $0.map(ring) }
            var feature = Feature(geometry: .multiPolygon(MultiPolygon(coordinates)))
            feature.properties = ["level": .string(level)]
            if let color { feature.properties?["color"] = .string(color) }
            return feature
        }
        let paints: [LaneDetail.Drawing.Paint] = [.island, .white, .yellow]
        set(map, ID.lanes, ([feature("road", next.road, nil), feature("own-road", next.ownRoad, nil)]
            + paints.map { feature("marks", (next.marks[$0] ?? []).map { [$0] }, $0.rawValue) }
            + paints.map { feature("own-marks", (next.ownMarks[$0] ?? []).map { [$0] }, $0.rawValue) }).compactMap { $0 })
        drawing = next
        if lanePaint != Paint(color: color, brightness: screen.brightness) {
            lanePaint = Paint(color: color, brightness: screen.brightness)
            for id in [ID.lanesLayer, ID.ownLanes] {
                try? map.updateLayer(withId: id, type: FillLayer.self) { layer in
                    layer.fillColor = .constant(StyleColor(rawValue: color))
                    layer.fillEmissiveStrength = .constant(screen.brightness)
                }
            }
            for id in [ID.laneMarks, ID.ownLaneMarks] { try? map.updateLayer(withId: id, type: FillLayer.self) { $0.fillEmissiveStrength = .constant(screen.brightness) } }
        }
        return true
    }

    private func clearLanes(_ map: MapboxMap) {
        if drawing != nil { set(map, ID.lanes, []) }
        drawing = nil
        drewAt = nil
    }

    /// The route being guided, under the path.
    private func guide(_ map: MapboxMap, pose: DrivePose, plane: ADASPlane, screen: Screen, eye: ADASEye) {
        if route?.points != screen.route || route?.plane != plane {
            route = (screen.route, plane, ADASRoute(screen.route.map { ($0.latitude, $0.longitude) }, plane: plane))
        }
        let detail = stream.laneDetail, isRaised = isOnDetail && lanes.isShown
        let line = route?.line.map { ADASRouteLine($0, at: pose, lift: lift, stands: stands) { isRaised ? detail.height(at: $0, near: $1, within: 8) : nil } }
        guard let line, line.points.count > 1 else {
            if isRouteDrawn { set(map, ID.guide, []) }
            isRouteDrawn = false
            return
        }
        if guideColor != screen.routeColor {
            guideColor = screen.routeColor
            try? map.updateLayer(withId: ID.guideLayer, type: LineLayer.self) { $0.lineColor = .constant(StyleColor(screen.routeColor)) }
            if raises == .fills { try? map.updateLayer(withId: ID.raisedGuide, type: FillLayer.self) { $0.fillColor = .constant(StyleColor(screen.routeColor)) } }
            else { try? map.updateLayer(withId: ID.raisedGuide, type: FillExtrusionLayer.self) { $0.fillExtrusionColor = .constant(StyleColor(screen.routeColor)) } }
        }
        func spot(_ point: ADASPoint) -> CLLocationCoordinate2D { let place = plane.coordinate(point); return CLLocationCoordinate2D(latitude: place.latitude, longitude: place.longitude) }
        if line.heights == nil {
            var feature = Feature(geometry: .lineString(LineString(line.points.map(spot))))
            feature.properties = ["road": .string("flat")]
            set(map, ID.guide, [feature])
        } else {
            set(map, ID.guide, line.pieces(from: eye).map { piece in
                var feature = Feature(geometry: .polygon(Polygon([(piece.ring + piece.ring.prefix(1)).map(spot)])))
                feature.properties = ["road": .string("raised"), "z": .number(piece.height ?? 0), "opacity": .number(piece.opacity)]
                return feature
            })
        }
        isRouteDrawn = true
    }

    private func text(_ meters: Double) -> String {
        let units = NavigationDistanceUnits(rawValue: UserDefaults.standard.string(forKey: NavigationDistanceUnits.key) ?? "") ?? .system
        let shown = units.measurement(meters), step: Double = shown.unit == .feet ? 5 : 1
        let value = (shown.value / step).rounded() * step
        if let last = distanceText, last.value == value, last.unit == shown.unit { return last.text } // formatting is slow, and the number rarely changes
        let text = Measurement(value: value, unit: shown.unit)
            .formatted(.measurement(width: .abbreviated, usage: .asProvided, numberFormatStyle: .number.precision(.fractionLength(0))))
        distanceText = (value, shown.unit, text)
        return text
    }

    private func set(_ map: MapboxMap, _ id: String, _ features: [Feature]) {
        if features.isEmpty { guard filled.remove(id) != nil else { return } } else { filled.insert(id) }
#if DEBUG
        if stream.timing != nil {
            stream.timing?.sources += 1
            // With a number on it, ADASLink hears when Mapbox has read it.
            if id == ID.path || id == ID.raised { return map.updateGeoJSONSource(withId: id, geoJSON: .featureCollection(FeatureCollection(features: features)), dataId: stream.timing?.send(at: ADASStream.now)) }
        }
#endif
        map.updateGeoJSONSource(withId: id, geoJSON: .featureCollection(FeatureCollection(features: features)))
    }

    private func clear(_ map: MapboxMap) {
        guard isDrawn || isRoadPainted else { return }
        for id in ID.sources { set(map, id, []) }
        if hasOwnModel {
            for car in [Car.own, .ownBraking] { try? map.updateLayer(withId: Self.source(of: car), type: ModelLayer.self) { $0.modelScale = .constant([0.001, 0.001, 0.001]) } }
            ownDrawn = nil
        }
        isRouteDrawn = false
        drawing = nil
        drewAt = nil
        stream.telemetry.areLanesOnMap = false
        painter.reset()
        isDrawn = false
        isRoadPainted = false
    }

    // MARK: Layers

    private struct Paint: Equatable { let color: String; let brightness: Double }
    private var paint: Paint?
    private var lanePaint: Paint?

    private func isReady(_ map: MapboxMap) -> Bool { map.sourceExists(withId: ID.path) }

    private func attach(_ next: MapboxMap) {
        guard map !== next else { return }
        subscriptions.removeAll()
        map = next
        filled = Set(ID.sources) // what an earlier screen left on it isn't known
        // A style that loads again has lost everything that was added to it.
        next.onStyleLoaded.observe { [weak self] _ in MainActor.assumeIsolated { self?.addLayers() } }.store(in: &subscriptions)
        if next.isStyleLoaded { addLayers() }
    }

    private func addLayers() {
        guard let map, !isReady(map) else { return }
        filled = []
        painter.reset()
        paint = nil
        isDrawn = false
        isRoadPainted = false
        isDrawnRaised = false
        isRouteDrawn = false
        guideColor = nil
        drawing = nil
        drewAt = nil
        lanePaint = nil
        hadRoute = false
        lanes.styleLoaded()
        do {
            for id in ID.sources {
                var source = GeoJSONSource(id: id)
                source.data = .featureCollection(FeatureCollection(features: []))
                source.tolerance = 0 // keep thin shapes as they are
                source.maxzoom = 20
                try map.addSource(source)
            }
            var road = FillLayer(id: ID.roadLayer, source: ID.road)
            road.slot = .middle
            road.filter = Exp(.eq) { Exp(.get) { "kind" }; ADASShape.Kind.road.rawValue }
            road.fillColor = .constant(StyleColor(rawValue: Self.roadColor))
            road.fillOpacity = .expression(Exp(.get) { "opacity" })
            road.fillAntialias = .constant(false) // no seams between the pieces
            try map.addLayer(road)

            var marks = FillLayer(id: ID.marks, source: ID.road)
            marks.slot = .middle
            marks.filter = Exp(.eq) { Exp(.get) { "kind" }; ADASShape.Kind.mark.rawValue }
            marks.fillColor = .constant(StyleColor(.white))
            marks.fillOpacity = .constant(0.75)
            try map.addLayer(marks)

            // The road the car is on covers the others, lines and all.
            for (id, level) in [(ID.lanesLayer, "road"), (ID.laneMarks, "marks"), (ID.ownLanes, "own-road"), (ID.ownLaneMarks, "own-marks")] {
                var lanes = FillLayer(id: id, source: ID.lanes)
                lanes.slot = .middle
                lanes.filter = Exp(.eq) { Exp(.get) { "level" }; level }
                if level.hasSuffix("road") {
                    lanes.fillColor = .constant(StyleColor(rawValue: Self.roadColor))
                    lanes.fillAntialias = .constant(false)
                } else { lanes.fillColor = .expression(Exp(.toColor) { Exp(.get) { "color" } }) }
                try map.addLayer(lanes)
            }

            try map.addLayer(Self.guideLayer())

            var ground = FillLayer(id: ID.ground, source: ID.path)
            ground.slot = .middle
            ground.fillColor = .expression(Exp(.toColor) { Exp(.get) { "color" } })
            ground.fillOpacity = .expression(Exp(.get) { "opacity" })
            ground.fillAntialias = .constant(false)
            ground.fillEmissiveStrength = .constant(1)
            try map.addLayer(ground)

            var blocks = FillExtrusionLayer(id: ID.blockLayer, source: ID.blocks)
            blocks.slot = .middle
            blocks.fillExtrusionColor = .expression(Exp(.toColor) { Exp(.get) { "color" } })
            blocks.fillExtrusionBase = .expression(Exp(.get) { "base" })
            blocks.fillExtrusionHeight = .expression(Exp(.get) { "top" })
            blocks.fillExtrusionEmissiveStrength = .constant(0.6)
            try map.addLayer(blocks)

            var label = SymbolLayer(id: ID.label, source: ID.labels)
            label.slot = .top
            label.textField = .expression(Exp(.get) { "text" })
            label.textSize = .constant(14)
            label.textColor = .constant(StyleColor(.white))
            label.textHaloColor = .constant(StyleColor(.black))
            label.textHaloWidth = .constant(1.2)
            label.textEmissiveStrength = .constant(1)
            label.textAnchor = .constant(.bottom)
            label.textOffset = .constant([0, -2.2])
            label.textAllowOverlap = .constant(true)
            label.textIgnorePlacement = .constant(true)
            try map.addLayer(label)
        } catch { stream.onEvent?("ADAS layers could not be added: \(error)") }
        // On their own, so that a problem with them leaves everything on flat roads.
        do {
            do { try addRaised(map) } catch where raises == .fills {
                stream.onEvent?("ADAS shapes for raised roads could not be lifted, using blocks: \(error)")
                for id in [ID.raisedGuide] + ID.raisedLayers where map.layerExists(withId: id) { try map.removeLayer(withId: id) }
                raises = .blocks
                try addRaised(map)
            }
        } catch { stream.onEvent?("ADAS shapes for raised roads could not be added: \(error)") }
        // On its own, so that a problem with the models leaves everything else, with blocks for cars.
        hasModels = false
        do {
            for car in Car.allCases {
                guard let url = Bundle.main.url(forResource: car.rawValue, withExtension: "glb") else { throw CocoaError(.fileNoSuchFile) }
                if !map.hasStyleModel(modelId: car.rawValue) { try map.addStyleModel(modelId: car.rawValue, modelUri: url.absoluteString) }
            }
            var cars = ModelLayer(id: ID.modelLayer, source: ID.models)
            cars.slot = .middle
            cars.modelId = .expression(Exp(.get) { "model" })
            cars.modelType = .constant(.common3d)
            cars.modelRotation = .expression(Exp(.get) { "rotation" })
            cars.modelTranslation = .expression(Exp(.get) { "lift" })
            cars.modelScale = .expression(Exp(.get) { "scale" })
            cars.modelColor = .expression(Exp(.toColor) { Exp(.get) { "color" } })
            cars.modelColorMixIntensity = .expression(Exp(.get) { "tint" })
            cars.modelEmissiveStrength = .constant(0.35) // so they stay readable at dusk
            cars.modelCastShadows = .constant(false) // the overlay draws its own under each car
            try map.addLayer(cars)
            hasModels = true
        } catch { stream.onEvent?("ADAS car models could not be loaded, showing blocks: \(error)") }
        hasOwnModel = false
        ownDrawn = nil
        guard hasModels else { return }
        do {
            for car in [Car.own, .ownBraking] {
                let id = Self.source(of: car)
                try map.addSource(ModelSource(id: id))
                var layer = ModelLayer(id: id, source: id)
                layer.slot = .middle
                layer.modelType = .constant(.common3d)
                layer.modelScale = .constant([0.001, 0.001, 0.001])
                layer.modelScaleTransition = StyleTransition(duration: 0, delay: 0)
                layer.modelTranslationTransition = StyleTransition(duration: 0, delay: 0)
                layer.modelEmissiveStrength = .constant(0.35)
                layer.modelCastShadows = .constant(false)
                try map.addLayer(layer)
            }
            hasOwnModel = true
        } catch {
            stream.onEvent?("ADAS own car could not get a source of its own: \(error)")
            for car in [Car.own, .ownBraking] {
                try? map.removeLayer(withId: Self.source(of: car))
                try? map.removeSource(withId: Self.source(of: car))
            }
        }
    }

    /// How shapes on a raised road are drawn: lifted fills, or thin blocks if the map doesn't take those.
    private enum Raises { case fills, blocks }
#if DEBUG
    private var raises = UserDefaults.standard.string(forKey: "adas-raise") == "blocks" ? Raises.blocks : .fills
#else
    private var raises = Raises.fills
#endif

    /// Blocks can't be see-through one by one, so the road's colour is mixed in instead.
    private static func solid(_ shape: ADASShape, on road: String?) -> ADASShape {
        var shape = shape
        let road = ADASColor(hex: road ?? roadColor) ?? ADASColor(0.73, 0.75, 0.83)
        shape.color = road.mixed(shape.color ?? road, shape.opacity)
        return shape
    }

    private func addRaised(_ map: MapboxMap) throws {
        for (tier, id) in ([ID.raisedGuide] + ID.raisedLayers).enumerated() {
            let isGuide = tier == 0, source = isGuide ? ID.guide : ID.raised, z = Exp(.get) { "z" }, color = isGuide ? nil : Exp(.toColor) { Exp(.get) { "color" } }
            if raises == .fills {
                var fill = FillLayer(id: id, source: source)
                fill.slot = .middle
                fill.fillZOffset = .expression(z)
                fill.fillOpacity = .expression(Exp(.get) { "opacity" })
                fill.fillEmissiveStrength = .constant(1)
                fill.fillAntialias = .constant(false)
                if let color { fill.fillColor = .expression(color); fill.filter = Exp(.eq) { Exp(.get) { "tier" }; Double(tier - 1) } } else { fill.filter = Exp(.eq) { Exp(.get) { "road" }; "raised" } }
                try map.addLayer(fill)
            } else {
                var block = FillExtrusionLayer(id: id, source: source)
                block.slot = .middle
                block.fillExtrusionBase = .expression(z)
                block.fillExtrusionHeight = .expression(Exp(.sum) { z; 0.03 })
                block.fillExtrusionVerticalGradient = .constant(false)
                block.fillExtrusionEmissiveStrength = .constant(1)
                block.fillExtrusionCastShadows = .constant(false)
                if let color { block.fillExtrusionColor = .expression(color); block.filter = Exp(.eq) { Exp(.get) { "tier" }; Double(tier - 1) } } else { block.filter = Exp(.eq) { Exp(.get) { "road" }; "raised" } }
                try map.addLayer(block)
            }
        }
    }

    private static func guideLayer() -> LineLayer {
        var line = LineLayer(id: ID.guideLayer, source: ID.guide)
        line.slot = .middle
        line.filter = Exp(.eq) { Exp(.get) { "road" }; "flat" }
        line.lineWidthUnit = .constant(.meters)
        line.lineWidth = .constant(ADASRouteLine.width)
        line.lineJoin = .constant(.round)
        line.lineCap = .constant(.butt)
        line.lineOpacity = .constant(0.6)
        line.lineEmissiveStrength = .constant(1)
        return line
    }

    /// The painted road goes under the app's route line, and the path over it. The route line comes and goes with a trip.
    private func arrange(_ map: MapboxMap, at now: Double) {
        guard now - checkedRoute > 1 else { return }
        checkedRoute = now
        let hasRoute = map.layerExists(withId: ID.route)
        defer { hadRoute = hasRoute }
        guard hasRoute, !hadRoute else { return }
        try? map.moveLayer(withId: ID.roadLayer, to: .below(ID.route))
        try? map.moveLayer(withId: ID.marks, to: .below(ID.route))
        try? map.moveLayer(withId: ID.ground, to: .above(ID.route))
        try? map.moveLayer(withId: ID.guideLayer, to: .above(ID.route)) // straight above it, so under the path
    }
}

/// Calls back once for every frame of the screen it is on. The phone's own display link stops when the phone locks, and CarPlay goes on.
struct ADASFrameClock: UIViewRepresentable {
    let framesPerSecond: Float
    let onFrame: @MainActor (Double) -> Void

    final class ClockView: UIView {
        var onFrame: (@MainActor (Double) -> Void)?
        var framesPerSecond: Float = 60 { didSet { if framesPerSecond != oldValue { setRate() } } }
        private var link: CADisplayLink?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            stop()
            guard let screen = window?.screen, let link = screen.displayLink(withTarget: self, selector: #selector(tick)) else { return }
            self.link = link
            setRate()
            link.add(to: .main, forMode: .common)
        }
        func stop() {
            link?.invalidate()
            link = nil
        }
        private func setRate() {
            link?.preferredFrameRateRange = CAFrameRateRange(minimum: min(30, framesPerSecond), maximum: framesPerSecond, preferred: framesPerSecond)
        }
        @objc private func tick(_ link: CADisplayLink) { onFrame?(link.targetTimestamp) }
    }

    func makeUIView(context: Context) -> ClockView {
        let view = ClockView()
        view.isUserInteractionEnabled = false
        view.isAccessibilityElement = false
        update(view)
        return view
    }
    func updateUIView(_ view: ClockView, context: Context) { update(view) }
    static func dismantleUIView(_ view: ClockView, coordinator: ()) { view.stop() }
    private func update(_ view: ClockView) {
        view.onFrame = onFrame
        view.framesPerSecond = framesPerSecond
    }
}
