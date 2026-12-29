import pathlib, sys
root = pathlib.Path(sys.argv[1]) / "GalaxyBluetooth"

def patch(name, old, new):
    p = root / name
    s = p.read_text()
    assert s.count(old) == 1, (name, s.count(old), old)
    p.write_text(s.replace(old, new))

patch("GalaxyRootView.swift", """        .task(id: scenePhase) {
#if targetEnvironment(simulator)
""", """        .task {
#if targetEnvironment(simulator)
            if let folder = ProcessInfo.processInfo.environment["TOUR_DIR"] { await tour(folder) }
#endif
        }
        .task(id: scenePhase) {
#if targetEnvironment(simulator)
            if ProcessInfo.processInfo.environment["TOUR_DIR"] != nil { return }
""")
patch("GalaxyRootView.swift", "    private func presentReport() {\n", """#if targetEnvironment(simulator)
    private func tour(_ folder: String) async {
        let env = ProcessInfo.processInfo.environment
        if let text = env["CAR_UI_FIXTURE"], let status = try? JSONDecoder().decode(CarStatus.self, from: Data(text.utf8)) { CarStore.shared.preview(status) }
        if let text = env["HOME_UI_FIXTURE"], let home = try? JSONDecoder().decode(HomeSnapshot.self, from: Data(text.utf8)) { homeLink.preview(home) }
        if let web = env["TOUR_WEB"] { server.useWebRoot(URL(fileURLWithPath: web, isDirectory: true)) }
        model.navigationEnabled = true
        model.opened = true
        model.tab = .car
        var last = ""
        while !Task.isCancelled {
            let text = (try? String(contentsOfFile: folder + "/command", encoding: .utf8)) ?? ""
            if text != last {
                last = text
                let parts = text.split(separator: "|", maxSplits: 2).map(String.init)
                if parts.count == 3 {
                    switch parts[1] {
                    case "bar": if let item = AppBarItem(rawValue: parts[2]) { selectBarItem(item) }
                    case "tab": if let tab = CompanionTab(rawValue: parts[2]) { model.developerMode = true; select(tab) }
                    case "path": select(.galaxy); galaxyPage.show(parts[2])
                    case "section": select(.galaxy); if let item = galaxyPage.sections.first(where: { $0.id == parts[2] }) { galaxyPage.activate(item) }
                    case "type":
                        if parts[2] == "on", let window = UIApplication.shared.connectedScenes.compactMap({ ($0 as? UIWindowScene)?.keyWindow }).first {
                            let field = UITextField(frame: CGRect(x: 40, y: 140, width: 200, height: 40)); field.backgroundColor = .systemYellow
                            window.addSubview(field); field.becomeFirstResponder(); BarTrial.field = field
                        } else { BarTrial.field?.resignFirstResponder(); BarTrial.field?.removeFromSuperview(); BarTrial.field = nil }
                    case "look": UserDefaults.standard.set(parts[2], forKey: AppAppearance.key)
                    default: break
                    }
                }
            }
            let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
            let state: [String: Any] = [
                "done": last, "tab": model.tab.rawValue, "current": currentBarItem.rawValue,
                "notes": BarTrial.notes, "shows": showsBar, "keyboard": keyboardVisible, "editor": editorFocused, "barHeight": Double(barHeight), "bodies": BarTrial.bodies,
                "bar": [BarTrial.frame.minX, BarTrial.frame.minY, BarTrial.frame.width, BarTrial.frame.height].map(Double.init),
                "side": sideStrip.map { Double($0.width) } ?? 0,
                "insets": [screenInsets.top, screenInsets.leading, screenInsets.bottom, screenInsets.trailing].map(Double.init),
                "window": [Double(scene?.keyWindow?.bounds.width ?? 0), Double(scene?.keyWindow?.bounds.height ?? 0)],
                "duo": DuoLayout.isEnabled, "ready": galaxyBarReady, "stalled": galaxyPage.stalled,
                "items": galaxyPage.barItems.map { $0.id + "=" + $0.label },
                "sections": galaxyPage.sections.map { $0.id + "=" + $0.label }]
            if let data = try? JSONSerialization.data(withJSONObject: state) { try? data.write(to: URL(fileURLWithPath: folder + "/state.json"), options: .atomic) }
            try? await Task.sleep(for: .milliseconds(200))
        }
    }
#endif
    private func presentReport() {
""")
patch("LoopbackServer.swift", """            guard transport.connected else { return .error(503, "Your comma is disconnected.""", """#if targetEnvironment(simulator)
            if let stub = ProcessInfo.processInfo.environment["TOUR_API"], let target = URL(string: stub + request.target) {
                guard let (body, reply) = try? await URLSession.shared.data(from: target), let http = reply as? HTTPURLResponse else { return .error(502, "No stand-in data.") }
                return LocalResponse(status: http.statusCode, headers: ["content-type": "application/json"], body: body)
            }
#endif
            guard transport.connected else { return .error(503, "Your comma is disconnected.""")
