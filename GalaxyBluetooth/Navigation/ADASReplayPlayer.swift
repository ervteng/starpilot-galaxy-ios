#if DEBUG
import SwiftUI
import CoreLocation
import UniformTypeIdentifiers

/// Plays a `.spadlog` through the same decoder, telemetry and map as a live drive. Only in debug builds.
/// The file is opened from the phone or simulator, and never part of the app or this repository.
@MainActor
final class ADASReplayPlayer: ObservableObject {
    static let shared = ADASReplayPlayer()

    @Published private(set) var name = ""
    @Published private(set) var isPlaying = false
    /// Seconds into the log.
    @Published private(set) var position = 0.0
    @Published var speed = 1.0 { didSet { if speed != oldValue { pin() } } }
    /// Drops the comma's position and gives a phone fix once a second instead.
    @Published var usesPhone = false { didSet { if usesPhone != oldValue { seek(to: position) } } }
    @Published var loop: ClosedRange<Double>?
    @Published var isRough = false
    @Published private(set) var message = ""
    private(set) var log: ADASLog?
    var duration: Double { log?.duration ?? 0 }

    private let stream = ADASStream.shared
    private var next = 0
    private var late: [(at: Double, packet: Data)] = []
    private var silentUntil = 0.0
    private var lastFix = -10.0
    private var timer: Timer?
    // The replay's own clock. It only runs forward, and stands still while paused.
    private var clock = 0.0
    private var origin = 0.0
    private var real = 0.0

    func open(_ url: URL) {
        let isScoped = url.startAccessingSecurityScopedResource()
        defer { if isScoped { url.stopAccessingSecurityScopedResource() } }
        guard let data = try? Data(contentsOf: url) else { message = "This file can't be read."; return }
        let log = ADASLog(data)
        guard log.entries.contains(where: { ADASFrame($0.packet) != nil }) else { message = "There are no SPAD packets in this file."; return }
        self.log = log
        name = url.lastPathComponent
        message = ""
        stream.replay = self
        clock = ADASStream.now
        seek(to: 0)
        play()
    }

    func close() {
        pause()
        timer = nil
        log = nil
        name = ""
        stream.replay = nil
    }

    func play() {
        guard log != nil, !isPlaying else { return }
        isPlaying = true
        pin()
        let timer = Timer(timeInterval: 1 / 60, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.advance() } }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    func pause() {
        timer?.invalidate()
        isPlaying = false
    }

    func seek(to time: Double) {
        guard let log else { return }
        let time = min(max(0, time), max(0, duration - 0.05))
        clock += 1 // well clear of what was played before
        origin = clock - time
        real = ADASStream.now
        next = log.entries.firstIndex { $0.sent >= time } ?? log.entries.count
        late = []
        silentUntil = 0
        lastFix = -10
        position = time
        stream.restartForReplay()
    }

    func dropOut() { silentUntil = clock + 0.6 }

    private func pin() { real = ADASStream.now }

    /// The replay's time for a frame that is shown at `time`.
    func time(for time: Double) -> Double { isPlaying ? clock + max(0, time - real) * speed : clock }

    private func advance() {
        guard isPlaying, let log else { return }
        let now = ADASStream.now
        clock += min(0.25, max(0, now - real)) * speed
        real = now
        while next < log.entries.count, log.entries[next].sent <= clock - origin {
            let entry = log.entries[next]
            next += 1
            if origin + entry.sent < silentUntil || (isRough && Double.random(in: 0..<1) < 0.1) { continue }
            late.append((origin + entry.sent + (isRough ? Double.random(in: 0.04...0.12) : 0), entry.packet))
        }
        late.sort { $0.at < $1.at }
        while let first = late.first, first.at <= clock {
            late.removeFirst()
            deliver(first.packet, at: first.at)
        }
        let at = clock - origin
        if abs(at - position) > 0.1 { position = at }
        if let loop, at >= loop.upperBound { seek(to: loop.lowerBound) } else if at >= duration { seek(to: 0) }
    }

    private func deliver(_ packet: Data, at time: Double) {
        guard let frame = ADASFrame(packet) else { return }
        if frame.hasPosition, time - lastFix >= 1 {
            lastFix = time
            stream.telemetry.take(ADASPhoneFix(time: time, latitude: frame.latitude, longitude: frame.longitude, heading: frame.heading, speed: frame.speed, accuracy: 5))
        }
        guard usesPhone else { stream.play(frame, at: time); return }
        var bytes = packet
        bytes[bytes.startIndex + 5] &= 0x7f
        if let frame = ADASFrame(bytes) { stream.play(frame, at: time) }
    }
}

/// The CarPlay Drive Map on the phone's or simulator's own screen, with the replay under it. It needs no CarPlay, comma or Bluetooth.
/// The map is the same view that CarPlay shows, in the shape of a common car screen.
struct ADASReplayScreen: View {
    let navigation: NavigationModel
    @ObservedObject private var player = ADASReplayPlayer.shared
    @StateObject private var markerPerspective = DriveMarkerPerspective()
    @AppStorage(ADASStream.enabledKey) private var isEnabled = true
    @State private var isLarge = false

    init(navigation: NavigationModel) { self.navigation = navigation }

    var body: some View {
        GeometryReader { screen in
            let isWide = screen.size.width > screen.size.height
            let layout = isWide ? AnyLayout(HStackLayout(spacing: 0)) : AnyLayout(VStackLayout(spacing: 0))
            let width = isWide && !isLarge ? screen.size.width * 0.6 : screen.size.width
            let height = isWide || isLarge ? screen.size.height : width * 0.6
            layout {
                map(height: height, phoneHeight: max(screen.size.width, screen.size.height))
                    .frame(width: width, height: height)
                    .clipped()
                if !isLarge { Form { ADASTuningView() } }
            }
        }
        .navigationTitle("Replay and tuning").navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button(isLarge ? "Show controls" : "Full map", systemImage: isLarge ? "slider.horizontal.3" : "arrow.up.left.and.arrow.down.right") { isLarge.toggle() }
            }
        }
    }

    @ViewBuilder private func map(height: CGFloat, phoneHeight: CGFloat) -> some View {
        if !isEnabled {
            hint("Turn on “Show path, lanes and cars” first.")
        } else if let token = NavigationMapPreference.activeToken {
            MapboxDriveMap(navigation: navigation, token: token, markerPerspective: markerPerspective, tripFrame: .zero,
                           carDisplay: CarDisplayMapOptions(overview: false, zoomFactor: 1, dashboard: false, phoneMapHeight: phoneHeight, mapHeight: height, maximumFPS: 60, freeDrive: true))
                .overlay { if player.log == nil { hint("Open a .spadlog to play a drive.") } }
        } else {
            hint("Turn on the Mapbox display map and add your public token first.")
        }
    }

    private func hint(_ text: String) -> some View {
        Text(text).font(.footnote.weight(.semibold)).multilineTextAlignment(.center).padding(12)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12)).padding()
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// Replay controls, tuning and what the map is working from.
struct ADASTuningView: View {
    @ObservedObject private var player = ADASReplayPlayer.shared
    @ObservedObject private var stream = ADASStream.shared
    @State private var tuning = ADASStream.shared.telemetry.tuning
    @State private var isChoosing = false

    var body: some View {
        Section("Replay") {
            Button(player.name.isEmpty ? "Open a .spadlog…" : player.name) { isChoosing = true }
                .fileImporter(isPresented: $isChoosing, allowedContentTypes: [.data]) { if case .success(let url) = $0 { player.open(url) } }
            if !player.message.isEmpty { Text(player.message).font(.footnote) }
            if player.log != nil {
                Slider(value: Binding(get: { player.position }, set: { player.seek(to: $0) }), in: 0...max(1, player.duration)) { Text("Position") }
                HStack {
                    Button(player.isPlaying ? "Pause" : "Play") { if player.isPlaying { player.pause() } else { player.play() } }
                    Spacer()
                    Text("\(player.position.formatted(.number.precision(.fractionLength(1)))) of \(player.duration.formatted(.number.precision(.fractionLength(0)))) s").monospacedDigit()
                }.buttonStyle(.borderless)
                Picker("Speed", selection: $player.speed) { ForEach([0.5, 1, 2], id: \.self) { Text("\($0.formatted())×").tag($0) } }
                Toggle("Loop these 8 s", isOn: Binding(get: { player.loop != nil }, set: { player.loop = $0 ? max(0, player.position - 4)...(player.position + 4) : nil }))
                Toggle("Phone position only", isOn: $player.usesPhone)
                Toggle("Rough Bluetooth: late and lost packets", isOn: $player.isRough)
                Button("Drop the stream for 0.6 s") { player.dropOut() }
                Button("Close the replay", role: .destructive) { player.close() }
            }
        }
        Section("What the map is using") {
            TimelineView(.periodic(from: .now, by: 0.25)) { _ in
                VStack(alignment: .leading, spacing: 3) { ForEach(state, id: \.0) { row in LabeledContent(row.0, value: row.1) } }.font(.footnote.monospacedDigit())
            }
        }
        Section("Tuning") {
            Picker("Place the car by", selection: $tuning.anchor) { ForEach(ADASTuning.Anchor.allCases, id: \.self) { Text($0.rawValue).tag($0) } }
            Picker("Lane count", selection: $tuning.countSource) { ForEach(ADASTuning.CountSource.allCases, id: \.self) { Text($0.rawValue).tag($0) } }
            Picker("Road", selection: $tuning.road) { ForEach(ADASTuning.Road.allCases, id: \.self) { Text($0.rawValue).tag($0) } }
            Picker("Cars", selection: $tuning.carStyle) { ForEach(ADASTuning.CarStyle.allCases, id: \.self) { Text($0.rawValue).tag($0) } }
            slider("Sideways smoothing", $tuning.sideShare, 0.03...1)
            slider("Distance smoothing", $tuning.distanceShare, 0.03...1)
            slider("Show lane lines above", $tuning.showLaneAbove, 0...0.95)
            slider("Hide lane lines below", $tuning.hideLaneBelow, 0...0.95)
            slider("Hold after silence, s", $tuning.hold, 0.2...2)
            slider("Fade, s", $tuning.fade, 0.1...2)
            slider("Camera closeness", $tuning.cameraCloser, -1...3)
            slider("Camera tilt", $tuning.cameraPitch, 65...78)
            slider("Car's place down the screen", $tuning.carDown, 0.5...0.95)
            slider("Path width, m", $tuning.pathWidth, 0.6...3)
            slider("Path taper", $tuning.pathTaper, 0...0.9)
            slider("Best delay, s", $tuning.bestDelay, 0...0.3)
            Button("Back to the starting values") { tuning = ADASTuning() }
        }
        .onChange(of: tuning) { _, new in stream.telemetry.tuning = new }
    }

    private func slider(_ title: String, _ value: Binding<Double>, _ range: ClosedRange<Double>) -> some View {
        VStack(alignment: .leading) {
            LabeledContent(title, value: value.wrappedValue.formatted(.number.precision(.fractionLength(2))))
            Slider(value: value, in: range).accessibilityLabel(title)
        }
    }

    private var state: [(String, String)] {
        let t = stream.telemetry
        func meters(_ value: Double?) -> String { value.map { $0.formatted(.number.precision(.fractionLength(2))) + " m" } ?? "none" }
        return [
            ("Stream", stream.isLive ? "live, \(stream.received) read, \(stream.dropped) dropped" : stream.needsPairing ? "locked: pair again" : "none"),
            ("Packet age", "\(Int(t.age * 1000)) ms"),
            ("Position", t.positionSource.rawValue),
            ("Lane from the left of our side", t.choice.map { choice in choice.lane.map { "\($0 + 1) of \(choice.lanes)" } ?? "settling, \(choice.lanes) lanes" } ?? "unknown"),
            ("Count from", t.chooser.road == nil ? "none" : t.chooser.source.rawValue + (t.chooser.source == .mapbox ? ", " + (stream.roads?.source.rawValue ?? "") : "")),
            ("Comma's map says", t.frame?.mapRoad.map { "\($0.sameWay) of \($0.total)" } ?? "nothing"),
            ("Moved right by", meters(t.shift)),
            ("Brake lights", t.brakeLights ? "on" : "off"),
            ("Driver steers", stream.driverSteers ? "yes" : "no"),
            ("Mapbox", stream.roads.map { $0.note.isEmpty ? $0.source.rawValue : $0.note } ?? "not asked"),
        ]
    }
}
#endif
