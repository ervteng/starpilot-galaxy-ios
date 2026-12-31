#if DEBUG && targetEnvironment(simulator)
import SwiftUI
import Combine
import CoreLocation
import CryptoKit
import MapKit
@_spi(Experimental) import MapboxMaps // for its own figures on how long a frame takes
import Network

/// Takes the place of Bluetooth while a Mac drives the app in the iOS Simulator. See docs/simulator.md.
///
/// `tools/simulator` on the Mac plays a log and sends what the comma would broadcast. The bytes go to the same closure that the Bluetooth connection calls,
/// so they are decrypted, checked and timed like the real thing. It listens to this Mac only, and is in no release build and no build for a device.
@MainActor
final class ADASLink: ObservableObject {
    enum Screen: String {
        /// The Drive Map on the whole screen, with nothing over it.
        case driveMap = "drive-map"
        /// The same map in the shape of a common car screen.
        case carMap = "car-map"
        /// The app's own navigation page.
        case navigation
    }

    /// Nil unless the app was started with `-adas-port`.
    static let shared: ADASLink? = {
        let port = UserDefaults.standard.integer(forKey: "adas-port")
        guard (1024...65535).contains(port) else { return nil }
        return ADASLink(port: UInt16(port), screen: UserDefaults.standard.string(forKey: "adas-screen").flatMap(Screen.init) ?? .driveMap)
    }()
    /// A throwaway key that anyone may know. It opens nothing but this link.
    private static let key = SymmetricKey(data: Data("starpilot simulator link, no key".utf8))

    let screen: Screen
    /// Where the map is on the screen, in pixels, so the Mac can cut it out.
    var mapFrame = CGRect.zero
    private let port: NWEndpoint.Port
    private var connection: NWConnection?
    private var frames = ADASLinkFrames()
    private weak var model: AppModel?
    private weak var map: MapboxMap?
    private weak var driver: ADASMapDriver?
    private var watching = Set<AnyCancelable>()
    private var idleAt = 0.0
    private var mapErrors: [String: Int] = [:]
    private var settling: Task<Void, Never>?
    private var routeChanges: AnyCancellable?
    /// While guiding: new routes because the car had left the old one, and the app's own refresh every two minutes.
    private var reroutes = 0, refreshes = 0
    private var measuring = Set<AnyCancelable>()

    private init(port: UInt16, screen: Screen) {
        self.port = NWEndpoint.Port(rawValue: port)!
        self.screen = screen
        ADASStream.shared.telemetry.usesPhone = false
        switch UserDefaults.standard.string(forKey: "adas-road") {
        case "own": ADASStream.shared.telemetry.tuning.road = .own
        case "painted": ADASStream.shared.telemetry.tuning.road = .painted
        default: break
        }
        // The token comes from the Mac's own file, through the environment, so that it isn't in the command line.
        if let token = ProcessInfo.processInfo.environment["ADAS_MAPBOX_TOKEN"].flatMap(NavigationMapPreference.publicToken) {
            UserDefaults.standard.set(token, forKey: NavigationMapPreference.tokenKey)
        }
    }

    /// Call once the app's Bluetooth closures are in place.
    func start(_ model: AppModel) {
        guard self.model == nil else { return }
        self.model = model
        model.wantsConnection = false // no search for a real comma meanwhile
        connect()
    }

    // MARK: Connection

    private func connect() {
        let options = NWProtocolTCP.Options()
        options.noDelay = true
        let next = NWConnection(host: "127.0.0.1", port: port, using: NWParameters(tls: nil, tcp: options))
        connection = next
        frames = ADASLinkFrames()
        next.stateUpdateHandler = { [weak self, weak next] state in
            MainActor.assumeIsolated {
                guard let self, let next, self.connection === next else { return }
                switch state {
                case .ready:
                    self.model?.bluetooth.onADASKey?(Self.key)
                    self.send(["event": "hello", "screen": self.screen.rawValue])
                    self.receive(next)
                case .failed, .waiting: self.retry() // the Mac's side isn't there yet
                default: break
                }
            }
        }
        next.start(queue: .main) // the same queue as the Bluetooth connection
    }

    private func retry() {
        connection?.cancel()
        connection = nil
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            guard let self, self.connection == nil else { return }
            self.connect()
        }
    }

    private func receive(_ from: NWConnection) {
        from.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self, weak from] data, _, isDone, error in
            MainActor.assumeIsolated {
                guard let self, let from, self.connection === from else { return }
                if let data { for message in self.frames.take(data) { self.handle(message) } }
                if isDone || error != nil { self.retry() } else { self.receive(from) }
            }
        }
    }

    private func handle(_ message: ADASLinkFrames.Message) {
        switch message {
        case .packet(let packet): model?.bluetooth.onADAS?(packet)
        case .command(let data):
            guard let command = try? JSONDecoder().decode(Command.self, from: data) else { return report("An unknown command arrived") }
            run(command)
        }
    }

    private func send(_ values: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: values, options: .sortedKeys) else { return }
        connection?.send(content: data + Data("\n".utf8), completion: .contentProcessed { _ in })
    }

    private func report(_ text: String) {
        print("ADAS-LINK \(text)")
        send(["event": "note", "text": text])
    }

    // MARK: Commands

    private struct Command: Decodable {
        struct Place: Decodable { let name: String; let address: String; let latitude, longitude: Double; let kind: String? }
        let `do`: String
        var rate: Double?
        var place: Place?
        var places: [Place]?
        var timeout: Double?
        /// Start measuring. Without it, stop and tell.
        var start: Bool?
        /// Latitude, longitude and bearing of places the route has to pass. The last one is the destination.
        var via: [[Double]]?
        /// A whole answer in the form of Mapbox Directions, for a road that no router knows.
        var document: String?
    }

    private func run(_ command: Command) {
        let stream = ADASStream.shared
        switch command.do {
        case "pace": stream.setPace(command.rate ?? 1)
        case "restart": stream.restartForReplay()
        case "settle": settle(timeout: command.timeout ?? 25)
        case "timing": measure(command.start == true)
        case "places": save(command.places ?? [])
        case "destination":
            guard let nav = model?.navigationServices.navigation, let place = command.place else { return }
            nav.setActive(true)
            Task {
                if let document = command.document {
                    nav.destination = Self.place(place)
                    nav.sendToComma = false
                    nav.followsUser = false
                    if let next = try? PhoneRoute.decodeMapboxRoutes(Data(document.utf8)).first { nav.useRoute(next) }
                } else { await nav.select(Self.place(place)) }
                report(nav.route == nil ? "No route was found" : "The route is ready")
                sendRoute(nav, why: "asked")
            }
        case "via":
            guard let nav = model?.navigationServices.navigation, let via = command.via else { return }
            Task {
                if let next = await Self.route(from: nav.goodLocation, via: via) { nav.useRoute(next) } else { report("No route was found through those places") }
                sendRoute(nav, why: "asked")
            }
        case "keep": // the route as it is, with no new one every two minutes
            guard let nav = model?.navigationServices.navigation, let route = nav.route else { return }
            nav.useRoute(route)
        case "go":
            guard let services = model?.navigationServices else { return }
            watchRoutes(services.navigation)
            Task {
                await services.navigation.start(connection: services.connection)
                report(services.navigation.navigating ? "Guidance has started" : "Guidance did not start")
            }
        case "end":
            guard let services = model?.navigationServices else { return }
            routeChanges = nil
            guard services.navigation.navigating else { return }
            Task { await services.navigation.end(connection: services.connection, phoneOnly: true) }
        default: report("An unknown command arrived")
        }
    }

    private static func place(_ place: Command.Place) -> NavigationPlace {
        let item = MKMapItem(placemark: MKPlacemark(coordinate: CLLocationCoordinate2D(latitude: place.latitude, longitude: place.longitude)))
        item.name = place.name
        return NavigationPlace(item: item, subtitle: place.address)
    }

    private func save(_ places: [Command.Place]) {
        guard let saved = model?.navigationServices.saved else { return }
        for old in saved.library.places { saved.remove(old) }
        saved.clearRecentDestinations()
        for place in places { saved.save(Self.place(place), as: place.kind.flatMap(SavedPlaceKind.init) ?? .favorite) }
    }

    /// The Mac moves the simulated location along this, and checks the guidance against it. It goes to the Mac only and is never printed.
    private func sendRoute(_ nav: NavigationModel, why: String) {
        guard let route = nav.route else { return send(["event": "route", "why": why, "points": [], "steps": []]) }
        func points(_ line: MKPolyline) -> [[Double]] {
            var points = [CLLocationCoordinate2D](repeating: .init(), count: line.pointCount)
            line.getCoordinates(&points, range: NSRange(location: 0, length: line.pointCount))
            return points.map { [$0.latitude, $0.longitude] }
        }
        // Each step ends at its maneuver.
        send(["event": "route", "why": why, "points": points(route.polyline), "steps": route.steps.map { step in
            ["type": step.maneuverType ?? "", "modifier": step.modifier ?? "", "text": step.instructions, "distance": step.distance] as [String: Any]
        }])
    }

    /// The app's own request with places in between that it passes without stopping, each in the direction the car went.
    private static func route(from origin: CLLocation?, via: [[Double]]) async -> PhoneRoute? {
        guard let origin, let token = NavigationMapPreference.activeToken, (1...23).contains(via.count), via.allSatisfy({ $0.count == 3 }), let end = via.last,
              let plain = try? PhoneRoute.mapboxURL(from: origin.coordinate, to: CLLocationCoordinate2D(latitude: end[0], longitude: end[1]), alternatives: false, token: token, bearing: nil),
              var url = URLComponents(url: plain, resolvingAgainstBaseURL: false), let cut = url.path.lastIndex(of: "/") else { return nil }
        url.path = url.path[...cut] + (["\(origin.coordinate.longitude),\(origin.coordinate.latitude)"] + via.map { "\($0[1]),\($0[0])" }).joined(separator: ";")
        let start = PhoneRoute.movingCourse(origin).map { "\($0),45" } ?? ""
        url.queryItems?.append(URLQueryItem(name: "bearings", value: ([start] + via.map { "\((Int($0[2].rounded()) % 360 + 360) % 360),45" }).joined(separator: ";")))
        url.queryItems?.append(URLQueryItem(name: "waypoints", value: "0;\(via.count)"))
        guard let address = url.url, let (data, status) = try? await InternetHTTP.get(address), status == 200 else { return nil }
        return try? PhoneRoute.decodeMapboxRoutes(data).first
    }

    /// A new route while guiding is told to the Mac, with the reason, so that rerouting shows up as what it is.
    private func watchRoutes(_ nav: NavigationModel) {
        reroutes = 0
        refreshes = 0
        routeChanges = nav.$routes.dropFirst().sink { [weak self, weak nav] next in
            MainActor.assumeIsolated {
                guard let self, let nav, nav.navigating, !next.isEmpty else { return }
                let hasLeft = nav.route.flatMap { old in nav.goodLocation.map { old.offCourse(at: $0) } } ?? false
                if hasLeft { self.reroutes += 1 } else { self.refreshes += 1 }
                DispatchQueue.main.async { MainActor.assumeIsolated { self.sendRoute(nav, why: hasLeft ? "off the route" : "refresh") } }
            }
        }
    }

    // MARK: How long things take

    private func measure(_ isStart: Bool) {
        let stream = ADASStream.shared
        measuring.removeAll()
        guard isStart else {
            var answer = stream.timing?.summary(at: ADASStream.now) ?? [:]
            answer["event"] = "timing"
            send(answer)
            stream.timing = nil
            return
        }
        stream.timing = ADASTiming(at: ADASStream.now)
        guard let map else { return }
        map.onRenderFrameFinished.observe { event in
            // The event has dates, and everything else here goes by the clock that never jumps.
            let ago = max(0, -event.timeInterval.end.timeIntervalSinceNow), took = event.timeInterval.end.timeIntervalSince(event.timeInterval.begin)
            MainActor.assumeIsolated { let end = ADASStream.now - ago; ADASStream.shared.timing?.addMapFrame(from: end - took, to: end) }
        }.store(in: &measuring)
        map.onSourceDataLoaded.observe { event in
            MainActor.assumeIsolated {
                let now = ADASStream.now
                if let id = event.dataId { ADASStream.shared.timing?.loaded(id, at: now) }
                else if event.tileId != nil, !event.sourceId.hasPrefix("adas-") || event.sourceId == MapboxLaneDetail.id { ADASStream.shared.timing?.note(.tilesCame, from: now, to: now) }
            }
        }.store(in: &measuring)
        map.collectPerformanceStatistics(PerformanceStatisticsOptions([.perFrame, .cumulative], samplingDurationMillis: 5000)) { found in
            // Names of layers and groups of the style, and milliseconds. No places.
            var values: [String: Any] = ["render": found.mapRenderDurationStatistics.medianMillis, "renderWorst": found.mapRenderDurationStatistics.maxMillis]
            if let calls = found.cumulativeStatistics?.drawCalls { values["drawCalls"] = Int(calls) }
            if let frame = found.perFrameStatistics {
                values["upload"] = frame.uploadDurationStatistics.medianMillis
                values["shadows"] = frame.shadowMapDurationStatistics.medianMillis
                values["groups"] = frame.topRenderGroups.prefix(4).map { ["name": $0.name, "ms": $0.durationMillis] as [String: Any] }
                values["layers"] = frame.topRenderLayers.prefix(6).map { ["name": $0.name, "ms": $0.durationMillis] as [String: Any] }
            }
            ADASStream.shared.timing?.map = values
        }.store(in: &measuring)
    }

    // MARK: Ready for a picture

    /// Follows the map that is on screen, to know when it has finished loading.
    func watch(_ next: MapboxMap, _ driver: ADASMapDriver) {
        self.driver = driver
        guard map !== next else { return }
        watching.removeAll()
        map = next
        next.onMapIdle.observe { [weak self] _ in MainActor.assumeIsolated { self?.idleAt = ADASStream.now } }.store(in: &watching)
        next.onMapLoadingError.observe { [weak self] error in
            // Only the kind. The message can hold the address that failed, with the token in it.
            MainActor.assumeIsolated { self?.mapErrors["\(error.type)", default: 0] += 1 }
        }.store(in: &watching)
    }

    /// Waits until the picture has stopped changing, then says so.
    private func settle(timeout: Double) {
        settling?.cancel()
        let asked = ADASStream.now
        settling = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(700)) // the last frames of the overlay
            guard let self, !Task.isCancelled else { return }
            let drawn = ADASStream.now
            while ADASStream.now - asked < timeout {
                self.map?.triggerRepaint() // a map that was already idle says so again
                try? await Task.sleep(for: .milliseconds(400))
                if Task.isCancelled { return }
                if self.idleAt > drawn { break }
            }
            try? await Task.sleep(for: .milliseconds(200))
            if !Task.isCancelled { self.sendState(isIdle: self.idleAt > drawn, after: ADASStream.now - asked) }
        }
    }

    private func sendState(isIdle: Bool, after seconds: Double) {
        let stream = ADASStream.shared, t = stream.telemetry, nav = model?.navigationServices.navigation
        var state: [String: Any] = [
            "event": "ready", "screen": screen.rawValue, "seconds": seconds, "mapIdle": isIdle, "mapErrors": mapErrors,
            "hasToken": NavigationMapPreference.activeToken != nil, "styleLoaded": map?.isStyleLoaded ?? false,
            "live": stream.isLive, "needsPairing": stream.needsPairing, "packets": stream.received, "unreadable": stream.dropped,
            "position": t.positionSource.rawValue, "overlay": t.opacity, "age": t.age, "cars": t.smoothed?.cars.count ?? 0, "brakeLights": t.brakeLights,
            "navigating": nav?.navigating ?? false, "routes": nav?.routes.count ?? 0, "hasLocation": nav?.goodLocation != nil, "navigationError": !(nav?.error ?? "").isEmpty,
            "map": [mapFrame.minX, mapFrame.minY, mapFrame.width, mapFrame.height].map { Int($0.rounded()) },
        ]
        if let nav, nav.navigating {
            state["instruction"] = nav.instruction
            state["toManeuver"] = nav.distanceToTurn.rounded()
            state["reroutes"] = reroutes
            state["refreshes"] = refreshes
        }
        if let driver {
            state["routeDrawn"] = driver.isRouteDrawn
            state["road"] = driver.road
            state["laneDetail"] = driver.laneDetailState
            state["laneSetting"] = driver.laneSetting
            state["zoom"] = (driver.cameraZoom * 10).rounded() / 10
            state["pathDrawn"] = driver.isPathDrawn
            state["pathReach"] = (t.smoothed?.reach ?? 0).rounded()
            if let shown = driver.pathShown() { state["pathShown"] = shown }
            state["standing"] = driver.standingCars()
            state["pathTone"] = (t.smoothed?.engaged ?? 0) > 0.9 && (t.smoothed?.blinker ?? 0) < 0.1 ? "clear" : "other"
            state["laneTurn"] = (t.laneTurn * 1800 / .pi).rounded() / 10
            if let lead = driver.leadFromLane() { state["leadFromLane"] = lead }
            if let problem = driver.laneProblem { state["laneProblem"] = problem }
            state["laneTiles"] = stream.laneDetail.tileCount
            state["lateLaneTiles"] = driver.lateLaneTiles
            state["roadHeight"] = (driver.roadHeight * 10).rounded() / 10
            if let seen = driver.inspect() {
                state["ownCarWhole"] = seen.isCarWhole
                state["ownCarOnRoad"] = seen.isCarOnRoad
                state["carsOffRoad"] = seen.carsOffRoad
                if let gap = seen.gapAhead { state["roadGap"] = gap }
            }
        }
        if let choice = t.choice { state["lanes"] = choice.lanes; if let lane = choice.lane { state["lane"] = lane + 1 } }
        send(state)
        // No place names or coordinates here, so this line can be shared.
        print("ADAS-LINK READY screen=\(screen.rawValue) mapIdle=\(isIdle) road=\(driver?.road ?? "none") laneSetting=\(driver?.laneSetting ?? "none") laneState=\(driver?.laneDetailState ?? "none") laneProblem=\(driver?.laneProblem ?? "none") live=\(stream.isLive) overlay=\(t.opacity) packets=\(stream.received)")
    }
}

/// The map alone, for pictures.
struct ADASLinkScreen: View {
    let link: ADASLink
    let navigation: NavigationModel
    @StateObject private var markerPerspective = DriveMarkerPerspective()
    @Environment(\.displayScale) private var displayScale
    @AppStorage(NavigationMapPreference.tokenKey) private var token = ""
    @AppStorage(AppAppearance.key) private var appearance = AppAppearance.system

    init(link: ADASLink, navigation: NavigationModel) {
        self.link = link
        self.navigation = navigation
    }

    var body: some View {
        GeometryReader { screen in
            let isCar = link.screen == .carMap
            // A car screen's shape, as large as fits.
            let height = isCar ? min(screen.size.height, screen.size.width * 0.6) : screen.size.height
            let width = isCar ? height / 0.6 : screen.size.width
            Group {
                if token.hasPrefix("pk.") {
                    MapboxDriveMap(navigation: navigation, token: token, markerPerspective: markerPerspective, tripFrame: .zero,
                                   carDisplay: CarDisplayMapOptions(overview: false, zoomFactor: 1, dashboard: false, phoneMapHeight: screen.size.height, mapHeight: height, maximumFPS: 60, freeDrive: true))
                } else { Text(verbatim: "No Mapbox token") }
            }
            .frame(width: width, height: height)
            .clipped()
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { frame in
                link.mapFrame = CGRect(x: frame.minX * displayScale, y: frame.minY * displayScale, width: frame.width * displayScale, height: frame.height * displayScale)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(Color.black)
        .ignoresSafeArea()
        .statusBarHidden()
        .persistentSystemOverlays(.hidden)
        .preferredColorScheme(appearance.scheme)
    }
}
#endif
