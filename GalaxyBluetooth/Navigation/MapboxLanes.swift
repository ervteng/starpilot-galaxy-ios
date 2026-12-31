import Foundation
import Combine
import CoreLocation
import MapboxNavigationCore

/// Mapbox's line for the road and its lane count, from the first of these that has one:
/// 1. the selected route, which the app already has
/// 2. the Navigation SDK's road graph
/// 3. a Directions request for the road just ahead
/// The comma's own count is the fallback after these.
///
/// Answers stay in memory and only the current one is kept, because Mapbox's terms don't allow storing them.
/// Not verified: whether the SDK counts lanes per direction, and how often it has a count at all.
@MainActor
final class MapboxLanes: @preconcurrency RoadLineSource {
    enum Source: String { case none = "None", route = "Route", graph = "Road graph", directions = "Directions" }

    private(set) var source = Source.none
    private(set) var note = ""
    private let token: String
    private let route: () -> PhoneRoute?
    private var policy = RoadAheadPolicy()
    private var current: (line: ADASRoadLine, graph: ADASGraphRoad?)?
    private var nextID = 0
    private var routeLine: ObjectIdentifier?
    private var routeCoordinates: [(latitude: Double, longitude: Double)] = []
    private var routeStops: [(index: Int, lanes: Int, isJunction: Bool)] = []
    private var request: Task<Void, Never>?
    private var pieces: [ADASGraphRoad.Piece] = []
    private var graphStarted: Double?
    private var horizon: AnyCancellable?
    private var requests = RequestBudget(store: .standard, name: "adas.directions", perHour: 300, perMonth: 20_000)
    private var trips = RequestBudget(store: .standard, name: "adas.trips", perHour: 4, perMonth: 500)

    var isAllowed: Bool { UserDefaults.standard.object(forKey: ADASStream.mapboxLanesKey) as? Bool ?? true }

    init(token: String, route: @escaping () -> PhoneRoute?) {
        self.token = token
        self.route = route
    }

    func restart() {
        request?.cancel()
        request = nil
        policy.restart()
        current = nil
        source = .none
    }

    /// The stream stopped. The Navigation SDK's session is paused, because it is billed by time.
    func pause() {
        guard current != nil || graphStarted != nil || request != nil else { return }
        restart()
        horizon = nil
        pieces = []
        guard graphStarted != nil else { return }
        graphStarted = nil
        let sdk = GalaxyNavigationSDK.provider(token: token).mapboxNavigation
        sdk.electronicHorizon().stopUpdatingEHorizon()
        if case .freeDrive = sdk.tripSession().currentSession.state { sdk.tripSession().setToIdle() }
    }

    func road(at now: Double, pose: DrivePose, speed: Double, plane: ADASPlane) -> (line: ADASRoadLine, lanes: Int)? {
        guard isAllowed else {
            if graphStarted != nil || current != nil { pause() }
            return nil
        }
        readRoute()
        if routeCoordinates.isEmpty { followGraph(at: now) }
        let place = current?.line.snap(pose), left = current.flatMap { current in place.map { current.line.length - $0.along } } ?? 0
        // The road graph needs a few seconds. Until then a request would be spent for nothing.
        let isWaiting = routeCoordinates.isEmpty && pieces.isEmpty && graphStarted.map { now - $0 < 10 } ?? false
        if !isWaiting, let question = policy.question(at: now, pose: pose, speed: speed, onLine: place != nil, left: left) { answer(question, plane: plane) }
        guard let current, let place = current.line.snap(pose) else { return nil }
        return (current.line, current.graph?.lanes(at: place) ?? current.line.lanes(at: place))
    }

    // MARK: 1. The selected route

    private func readRoute() {
        let route = route(), line = route.map { ObjectIdentifier($0.polyline) }
        guard line != routeLine else { return }
        routeLine = line
        routeCoordinates = []
        routeStops = []
        if let route, route.directionsProvider.hasPrefix("Mapbox") {
            let points = route.polyline.points()
            routeCoordinates = (0..<route.polyline.pointCount).map { (points[$0].coordinate.latitude, points[$0].coordinate.longitude) }
            routeStops = route.laneStops.map { ($0.index, $0.lanes, $0.isJunction) }
        }
        restart()
    }

    private func answer(_ question: RoadAheadPolicy.Question, plane: ADASPlane) {
        let id = nextID + 1
        if let line = ADASRoadLine.part(of: routeCoordinates, stops: routeStops, id: id, near: question.pose, ahead: question.distance, plane: plane) {
            keep(line, nil, .route)
        } else if let road = ADASGraphRoad(id: id, pieces: pieces, plane: plane), road.line.snap(question.pose) != nil {
            keep(road.line, road, .graph)
        } else { ask(question, plane: plane) }
    }

    private func keep(_ line: ADASRoadLine, _ graph: ADASGraphRoad?, _ from: Source) {
        nextID += 1
        current = (line, graph)
        source = from
        policy.answered(length: line.length)
    }

    // MARK: 2. The road graph

    private func followGraph(at now: Double) {
#if DEBUG
        // It follows the phone, and a replay is somewhere else. Directions still answers for the replay.
        if ADASStream.shared.replay != nil { return }
#if targetEnvironment(simulator)
        if ADASLink.shared != nil { return }
#endif
#endif
        if let started = graphStarted, now - started > 3600 { // Mapbox bills another trip each hour
            guard trips.spend(at: Date()) else { pause(); return }
            graphStarted = now
        }
        let sdk = GalaxyNavigationSDK.provider(token: token).mapboxNavigation, session = sdk.tripSession()
        if let started = graphStarted {
            // The app's own guidance ended our session. Starting takes a moment, so not right away.
            guard now - started > 30, case .idle = session.currentSession.state else { return }
            graphStarted = nil
            pieces = []
        }
        guard case .idle = session.currentSession.state else { return } // the app's own guidance is running
        guard trips.spend(at: Date()) else {
            note = "Mapbox's lane counts are off until next month, to stay inside the free amount."
            return
        }
        graphStarted = now
        let graph = sdk.electronicHorizon().roadMatching.roadGraph
        horizon = sdk.electronicHorizon().eHorizonEvents.receive(on: DispatchQueue.main).sink { [weak self] status in
            guard let event = status.event as? EHorizonStatus.Events.PositionUpdated else { return }
            MainActor.assumeIsolated { self?.read(event.startingEdge, graph) }
        }
        sdk.electronicHorizon().startUpdatingEHorizon()
        session.startFreeDrive()
    }

    /// The most likely way ahead, edge by edge.
    private func read(_ start: RoadGraph.Edge, _ graph: RoadGraph) {
        var edges: [RoadGraph.Edge] = [start]
        while edges.count < 40, let next = edges[edges.count - 1].outletEdges.min(by: { a, b in a.level != b.level ? a.level < b.level : a.probability > b.probability }) { edges.append(next) }
        guard edges.map(\.identifier) != pieces.map(\.id) else { return }
        var found: [ADASGraphRoad.Piece] = []
        for edge in edges {
            guard let shape = graph.edgeShape(edgeIdentifier: edge.identifier) else { break } // no gaps in the line
            let lanes = graph.edgeMetadata(edgeIdentifier: edge.identifier)?.laneCount ?? 0
            found.append(.init(id: edge.identifier, coordinates: shape.coordinates.map { .init(latitude: $0.latitude, longitude: $0.longitude) },
                               lanes: Int(min(lanes, 12)), forks: edge.outletEdges.count > 1))
        }
        pieces = found
    }

    // MARK: 3. Directions

    private func ask(_ question: RoadAheadPolicy.Question, plane: ADASPlane) {
        guard requests.spend(at: Date()) else {
            note = "Mapbox's lane counts are off for now, to stay inside the free amount."
            return
        }
        let here = plane.coordinate(question.pose.point), there = plane.coordinate(question.pose.place(ahead: question.distance, left: 0))
        let bearing = Int((question.pose.h * 180 / .pi).rounded()), course = (bearing % 360 + 360) % 360
        var url = URLComponents()
        url.scheme = "https"
        url.host = "api.mapbox.com"
        url.path = String(format: "/directions/v5/mapbox/driving/%.6f,%.6f;%.6f,%.6f", locale: Locale(identifier: "en_US_POSIX"), here.longitude, here.latitude, there.longitude, there.latitude)
        url.queryItems = [.init(name: "steps", value: "true"), .init(name: "geometries", value: "geojson"), .init(name: "overview", value: "full"),
                          .init(name: "bearings", value: "\(course),45;\(course),60"), .init(name: "access_token", value: token)]
        guard let address = url.url else { return }
        nextID += 1
        let id = nextID
        request?.cancel()
        request = Task { [weak self] in
            let answer = try? await InternetHTTP.get(address)
            guard !Task.isCancelled, let self, self.policy.asked == question else { return }
            if let (data, status) = answer, status == 200, let (line, length) = ADASRoadLine.directions(data, id: id, plane: plane),
               RoadAheadPolicy.isUsable(line, length: length, question: question) {
                self.keep(line, nil, .directions)
            } else {
                self.note = "Mapbox had no answer for the road ahead."
                self.policy.answered()
            }
        }
    }
}
