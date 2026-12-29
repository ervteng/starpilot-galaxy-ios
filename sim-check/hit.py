import sys
p = sys.argv[1] + "/tests/IntegrationUITests.swift"
s = open(p).read()
new = '''
    func testFirstTap() {
        let app = XCUIApplication()
        let ids = ["home", "map", "settings", "routes", "more"]
        app.launchArguments = ["-galaxy.app.navigationEnabled", "YES"]
        XCUIDevice.shared.orientation = .portrait
        app.launch()
        for turn in 0..<30 {
            let sideways = turn % 3 != 2
            XCUIDevice.shared.orientation = sideways ? .landscapeLeft : .portrait
            Thread.sleep(forTimeInterval: 1)
            app.terminate()
            launchGalaxyFixture(app)
            guard app.webViews.staticTexts["Home selected"].waitForExistence(timeout: 90) else { print("HIT \\(turn) no page"); continue }
            Thread.sleep(forTimeInterval: 0.8)
            let first = turn % 5
            let start = Date()
            var line = "HIT \\(turn) \\(sideways ? "side" : "up")"
            var missed: String?
            for k in 0..<5 {
                let id = ids[(first + k) % 5]
                let asked = Date().timeIntervalSince(start)
                let ok = app.buttons["main-tab-" + id].isHittable
                line += String(format: " %@=%@@%.2f+%.2f", id, ok ? "yes" : "NO", asked, Date().timeIntervalSince(start) - asked)
                if !ok { missed = id; break }
            }
            let target = missed ?? ids[first]
            app.buttons["main-tab-" + target].coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
            line += String(format: " tap %@@%.2f", target, Date().timeIntervalSince(start))
            let worked: Bool
            switch target {
            case "home": worked = app.descendants(matching: .any)["car-page"].waitForExistence(timeout: 20)
            case "settings": worked = app.webViews.staticTexts["Toggles selected"].waitForExistence(timeout: 20)
            case "routes": worked = app.webViews.staticTexts["Routes selected"].waitForExistence(timeout: 20)
            case "more": worked = app.staticTexts["Your comma"].waitForExistence(timeout: 20)
            default:
                worked = app.buttons["main-tab-map"].wait(for: \\.isSelected, toEqual: true, timeout: 20)
            }
            line += worked ? " WORKED" : " DEAD"
            if let missed { line += app.buttons["main-tab-" + missed].isHittable ? " again=yes" : " again=NO" }
            print(line)
        }
    }

    func testOneBarOnEveryTab() {'''
s = s.replace("\n    func testOneBarOnEveryTab() {", new, 1)
open(p, "w").write(s)
