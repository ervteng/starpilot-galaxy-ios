import Foundation
import Combine
import CoreLocation
import CryptoKit

/// Between the Bluetooth connection and the map: opens packets away from the main thread and feeds the shared telemetry.
/// It has no way to send anything to the comma.
@MainActor
final class ADASStream: ObservableObject {
    static let shared = ADASStream()
    static let enabledKey = "adas.enabled"
    static let mapboxLanesKey = "adas.mapboxLanes"
    /// On unless the person turned it off. Without the comma's plugin nothing arrives, and the map stays as it was.
    static var isEnabled: Bool { UserDefaults.standard.object(forKey: enabledKey) as? Bool ?? true }

    let telemetry = ADASTelemetry()
    /// Mapbox's own lanes near the car, read from whichever map shows them. In memory only.
    let laneDetail = LaneDetail()
    /// Packets arrive and there is a position to draw at. The map's camera follows the telemetry only while this is true.
    @Published private(set) var isLive = false
    /// The comma sends, but this phone can't read it. It has to be paired again.
    @Published private(set) var needsPairing = false
    @Published private(set) var driverSteers = false
    private(set) var received = 0
    private(set) var dropped = 0
    var onEvent: ((String) -> Void)?
    /// Keeps the lane source alive. The telemetry only points to it.
    var roads: MapboxLanes? {
        didSet {
            oldValue?.pause()
            telemetry.roads = roads
        }
    }

    /// Used on its own queue only.
    private final class Reader: @unchecked Sendable {
        let queue = DispatchQueue(label: "adas.stream", qos: .userInteractive)
        var opener = ADASStreamOpener()
    }
    private let reader = Reader()
    private var lastPacket = -Double.infinity
    private var lastFrame = -Double.infinity
    private var lastFix: Date?
    private var watch: Task<Void, Never>?

    /// The clock for packets, fixes and frames.
    static var now: Double { ProcessInfo.processInfo.systemUptime }

#if DEBUG
    /// The simulator link can play a log faster, or hold one moment for a picture: rate 1 is real time and 0 stands still.
    private var pace: (rate: Double, real: Double, shown: Double)?
    /// The picture stands still. Packets keep arriving and are still read, so the stream stays live, but they no longer move anything.
    var isHeld: Bool { pace?.rate == 0 }
    func setPace(_ rate: Double) {
        let real = Self.now
        pace = (min(5, max(0, rate)), real, clock(real))
    }
    /// How long things take, while `capture.py timing` asks.
    var timing: ADASTiming?
#endif
    /// Notes how long this takes, in debug builds that were asked to.
    func timed<T>(_ part: ADASTimedPart, _ work: () -> T) -> T {
#if DEBUG
        guard timing != nil else { return work() }
        let start = Self.now
        defer { let end = Self.now; timing?.add(part, end - start, at: end) }
#endif
        return work()
    }
    /// The overlay's time for a real one. The same thing, except on the simulator link.
    private func clock(_ time: Double) -> Double {
#if DEBUG
        if let pace { return pace.shown + (time - pace.real) * pace.rate }
#endif
        return time
    }

    /// The pairing key of the verified connection, or nil when it closes.
    func use(pairingKey key: SymmetricKey?) {
        let reader = reader
        reader.queue.async { reader.opener.use(pairingKey: key) }
        needsPairing = false
    }

    /// One Bluetooth notification.
    func receive(_ packet: Data) {
#if DEBUG
        guard replay == nil else { return }
#endif
        let now = clock(Self.now), reader = reader
        reader.queue.async { [weak self] in
            let frame = reader.opener.open(packet, at: now).flatMap { ADASFrame($0) }
            let isLocked = reader.opener.needsPairing(at: now), isData = packet.count == ADASStreamOpener.dataLength
            DispatchQueue.main.async { [weak self] in self?.took(frame, isData: isData, isLocked: isLocked, at: now) }
        }
    }

    private func took(_ frame: ADASFrame?, isData: Bool, isLocked: Bool, at now: Double) {
        if needsPairing != isLocked { needsPairing = isLocked }
        guard let frame else {
            if isData { dropped += 1 }
            return
        }
        play(frame, at: now)
    }

    /// Also used by the replay player, which has a clock of its own.
    func play(_ frame: ADASFrame, at now: Double) {
        received += 1
        let real = Self.now
#if DEBUG
        if timing != nil, !isHeld { timing?.addPacket(behind: clock(real) - frame.stamp, at: real) }
#endif
        if real - lastPacket > 60 { telemetry.reset() }
        lastPacket = real
#if DEBUG
        if isHeld { return }
#endif
        // Mapbox is asked only while a map is really showing this.
        telemetry.roads = real - lastFrame < 5 ? roads : nil
        timed(.packets) { telemetry.take(frame, at: now) }
        let steers = frame.engaged && frame.driverSteers
        if driverSteers != steers { driverSteers = steers }
        if !isLive, telemetry.positionSource != .none {
            isLive = true
            onEvent?("ADAS stream started")
            watchForSilence()
        }
    }

    /// The map is about to draw a frame that shows at `time`. Gives the telemetry's time for it.
    func willDraw(at time: Double, fix: CLLocation?) -> Double {
        lastFrame = Self.now
#if DEBUG
        if let replay { return replay.time(for: time) }
#endif
        take(fix)
        return clock(time)
    }

#if DEBUG
    weak var replay: ADASReplayPlayer? {
        didSet {
            guard replay !== oldValue else { return }
            restartForReplay()
            if replay == nil { isLive = false; driverSteers = false }
        }
    }
    func restartForReplay() { telemetry.reset() }
#endif

    /// The phone's own position, for when the comma has none.
    private func take(_ fix: CLLocation?) {
        guard let fix, fix.timestamp != lastFix, fix.horizontalAccuracy >= 0 else { return }
        lastFix = fix.timestamp
        telemetry.take(ADASPhoneFix(time: clock(Self.now + fix.timestamp.timeIntervalSinceNow), latitude: fix.coordinate.latitude, longitude: fix.coordinate.longitude,
                                    heading: fix.course >= 0 ? fix.course * .pi / 180 : nil, speed: max(0, fix.speed), accuracy: fix.horizontalAccuracy))
    }

    /// After 3 s of silence the map goes back to its usual camera. The overlay itself has faded by then.
    /// Mapbox's session is kept for 2 minutes, so that a short dropout doesn't start another billed one.
    private func watchForSilence() {
        watch?.cancel()
        watch = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(500)) } catch { return }
                guard let self else { return }
#if DEBUG
                if self.replay != nil { continue } // a paused replay keeps its picture
#endif
                let now = Self.now, silence = now - self.lastPacket
                if silence > 3, self.isLive {
                    self.isLive = false
                    self.driverSteers = false
                    self.onEvent?("ADAS stream stopped; packets=\(self.received); unreadable=\(self.dropped)")
                }
                if max(silence, now - self.lastFrame) > 120 { self.roads?.pause() }
                if silence > 120 { return }
            }
        }
    }
}
