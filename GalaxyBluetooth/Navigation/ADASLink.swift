#if DEBUG && targetEnvironment(simulator)
import SwiftUI
import Combine
import CoreLocation
import CryptoKit
import MapKit
import MapboxMaps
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

    private init(port: UInt16, screen: Screen) {
        self.port = NWEndpoint.Port(rawValue: port)!
        self.screen = screen
        switch UserDefaults.standard.string(forKey: "adas-road") {
        case "detail": ADASStream.shared.telemetry.tuning.road = .detail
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
    }

    private func run(_ command: Command) {
        let stream = ADASStream.shared
        switch command.do {
        case "pace": stream.setPace(command.rate ?? 1)
        case "restart": stream.restartForReplay()
        case "settle": settle(timeout: command.timeout ?? 25)
        case "places": save(command.places ?? [])
        case "destination":
            guard let nav = model?.navigationServices.navigation, let place = command.place else { return }
            Task {
                await nav.select(Self.place(place))
                report(nav.route == nil ? "No route was found" : "The route is ready")
                sendRoute(nav)
            }
        case "go":
            guard let services = model?.navigationServices else { return }
            Task {
                await services.navigation.start(connection: services.connection)
                report(services.navigation.navigating ? "Guidance has started" : "Guidance did not start")
            }
        case "end":
            guard let services = model?.navigationServices else { return }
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

    /// The Mac moves the simulated location along this. It goes to the Mac only and is never printed.
    private func sendRoute(_ nav: NavigationModel) {
        guard let line = nav.route?.polyline else { return }
        var points = [CLLocationCoordinate2D](repeating: .init(), count: line.pointCount)
        line.getCoordinates(&points, range: NSRange(location: 0, length: line.pointCount))
        send(["event": "route", "points": points.map { [$0.latitude, $0.longitude] }])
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
        if let driver {
            state["road"] = driver.road
            state["laneDetail"] = driver.laneDetailState
            state["laneTiles"] = stream.laneDetail.tileCount
            state["lateLaneTiles"] = driver.lateLaneTiles
            state["roadHeight"] = (driver.roadHeight * 10).rounded() / 10
        }
        if let choice = t.choice { state["lanes"] = choice.lanes; if let lane = choice.lane { state["lane"] = lane + 1 } }
        send(state)
        // No place names or coordinates here, so this line can be shared.
        print("ADAS-LINK READY screen=\(screen.rawValue) mapIdle=\(isIdle) road=\(driver?.road ?? "none") live=\(stream.isLive) overlay=\(t.opacity) packets=\(stream.received)")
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
            let height = isCar ? screen.size.width * 0.6 : screen.size.height
            Group {
                if token.hasPrefix("pk.") {
                    MapboxDriveMap(navigation: navigation, token: token, markerPerspective: markerPerspective, tripFrame: .zero,
                                   carDisplay: CarDisplayMapOptions(overview: false, zoomFactor: 1, dashboard: false, phoneMapHeight: screen.size.height, mapHeight: height, maximumFPS: 60, freeDrive: true))
                } else { Text(verbatim: "No Mapbox token") }
            }
            .frame(width: screen.size.width, height: height)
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
