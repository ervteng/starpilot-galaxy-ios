import sys
r = sys.argv[1]
def sub(path, pairs):
    s = open(r + path).read()
    for a, b in pairs:
        assert s.count(a) == 1, (path, a, s.count(a)); s = s.replace(a, b)
    open(r + path, "w").write(s)
sub("/GalaxyBluetooth/CompanionChrome.swift", [
 ('if item == current { TabSelectionCapsule().matchedGeometryEffect(id: "activeTab", in: selection) }',
  'if item == current && BarProbe.kind != "nolight" { if BarProbe.kind == "nomatch" { TabSelectionCapsule() } else { TabSelectionCapsule().matchedGeometryEffect(id: "activeTab", in: selection) } }'),
 ('.glassEffect(.regular.tint(.purple.opacity(0.08)).interactive(), in: shape)',
  '.glassEffect(.regular.tint(.purple.opacity(0.08)).interactive(BarProbe.kind != "nopress"), in: shape)'),
 ('struct AppBottomBar: View {', '''enum BarProbe {
    static let kind = ProcessInfo.processInfo.environment["BAR_KIND"] ?? ""
    static var started = false
    static func start() {
        guard !started, let out = ProcessInfo.processInfo.environment["BAR_LOG"] else { return }
        started = true
        Timer.scheduledTimer(withTimeInterval: 0.4, repeats: true) { _ in
            guard let window = UIApplication.shared.connectedScenes.compactMap({ ($0 as? UIWindowScene)?.keyWindow }).first else { return }
            var line = String(format: "%.2f", Date().timeIntervalSince1970)
            for x in [256.0, 367.0, 478.0, 588.0, 699.0] {
                let point = CGPoint(x: x, y: 390)
                let view = window.hitTest(point, with: nil)
                let sel = NSSelectorFromString("_accessibilityHitTest:withEvent:")
                var ax = "none"
                if window.responds(to: sel), let method = window.method(for: sel) {
                    typealias F = @convention(c) (AnyObject, Selector, CGPoint, AnyObject?) -> Unmanaged<AnyObject>?
                    if let hit = unsafeBitCast(method, to: F.self)(window, sel, point, nil)?.takeUnretainedValue() as? NSObject {
                        ax = "\\(type(of: hit)) \\(hit.accessibilityLabel ?? "-") \\(hit.accessibilityFrame)"
                    }
                }
                line += " | \\(Int(x)) view \\(view.map { String(describing: type(of: $0)) } ?? "none") ax \\(ax)"
            }
            if let file = FileHandle(forWritingAtPath: out) { file.seekToEndOfFile(); file.write(Data((line + "\\n").utf8)); file.closeFile() }
        }
    }
}

struct AppBottomBar: View {'''),
 ('        .animation(reduceMotion ? nil : CompanionMotion.selection, value: current)\n        .padding(4)',
  '        .animation(reduceMotion ? nil : CompanionMotion.selection, value: current)\n        .onAppear { BarProbe.start() }\n        .padding(4)'),
])
new = '''
    func testWhyHome() {
        let app = XCUIApplication()
        app.launchArguments = ["-galaxy.app.navigationEnabled", "YES"]
        XCUIDevice.shared.orientation = .portrait
        app.launch()
        XCUIDevice.shared.orientation = .landscapeLeft
        Thread.sleep(forTimeInterval: 1.5)
        var dumped = false
        for turn in 0..<16 {
            for kind in ["base", "still", "nomatch", "nopress", "nolight"] {
                let log = "/tmp/bar-\\(kind)-\\(turn).txt"
                FileManager.default.createFile(atPath: log, contents: nil)
                app.launchEnvironment["BAR_KIND"] = kind
                app.launchEnvironment["BAR_LOG"] = log
                app.terminate()
                launchGalaxyFixture(app, motionEnabled: kind != "still")
                guard app.webViews.staticTexts["Home selected"].waitForExistence(timeout: 90) else { print("WHY \\(kind) \\(turn) no page"); continue }
                Thread.sleep(forTimeInterval: 0.8)
                let home = app.buttons["main-tab-home"], start = Date()
                var line = String(format: "WHY %@ %d %.2f", kind, turn, start.timeIntervalSince1970)
                var bad = false
                while Date().timeIntervalSince(start) < 4 {
                    let at = Date().timeIntervalSince(start), ok = home.isHittable
                    bad = bad || !ok
                    line += String(format: " %.1f%@", at, ok ? "y" : "N")
                    Thread.sleep(forTimeInterval: 0.3)
                }
                if bad && !dumped { dumped = true; try? app.debugDescription.write(toFile: "/tmp/bar-tree.txt", atomically: true, encoding: .utf8) }
                home.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
                line += app.descendants(matching: .any)["car-page"].waitForExistence(timeout: 20) ? " WORKED" : " DEAD"
                line += home.isHittable ? " after=y" : " after=N"
                print(line)
            }
        }
    }

    func testOneBarOnEveryTab() {'''
sub("/tests/IntegrationUITests.swift", [("\n    func testOneBarOnEveryTab() {", new)])
