import pathlib, sys
root = pathlib.Path(sys.argv[1]) / "GalaxyBluetooth"
def patch(name, old, new):
    p = root / name; s = p.read_text()
    assert s.count(old) == 1, (name, s.count(old), old)
    p.write_text(s.replace(old, new))
patch("CompanionChrome.swift", "struct AppBottomBar: View {\n", """enum BarTrial {
    static let n = Int(ProcessInfo.processInfo.environment["TRIAL"] ?? "") ?? 0
    nonisolated(unsafe) static var frame = CGRect.zero
    nonisolated(unsafe) static var bodies = 0
    nonisolated(unsafe) static var notes: [String] = []
    nonisolated(unsafe) static var field: UITextField?
    static func covers(_ note: Notification) -> Bool {
        guard let end = note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect else { return false }
        let screen = (note.object as? UIScreen)?.bounds ?? UIScreen.main.bounds
        return end.intersection(screen).height > 0 && end.height > 0
    }
    static func log(_ name: String, _ note: Notification) {
        let end = note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect ?? .null
        let begin = note.userInfo?[UIResponder.keyboardFrameBeginUserInfoKey] as? CGRect ?? .null
        let screen = (note.object as? UIScreen)?.bounds ?? .null
        notes.append("\\(name) begin \\(begin) end \\(end) screen \\(screen) local \\(note.userInfo?[UIResponder.keyboardIsLocalUserInfoKey] ?? "-") took \\(note.userInfo?[UIResponder.keyboardAnimationDurationUserInfoKey] ?? "-")")
    }
}

struct AppBottomBar: View {
""")
patch("GalaxyRootView.swift", "        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillShowNotification)) { _ in keyboardVisible = true }\n        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillHideNotification)) { _ in keyboardVisible = false }\n",
"""        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillShowNotification)) { note in
            BarTrial.log("willShow", note)
            if BarTrial.n == 0 { keyboardVisible = true }
            if BarTrial.n == 6 { keyboardVisible = BarTrial.covers(note) }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillHideNotification)) { note in BarTrial.log("willHide", note); keyboardVisible = false }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillChangeFrameNotification)) { note in
            BarTrial.log("willChange", note)
            if BarTrial.n == 7 { keyboardVisible = BarTrial.covers(note) }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardDidShowNotification)) { note in BarTrial.log("didShow", note) }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardDidHideNotification)) { note in BarTrial.log("didHide", note) }
""")
patch("GalaxyRootView.swift", "                        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { if sideStrip == nil { barHeight = $0 } }\n",
      """                        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { if sideStrip == nil { barHeight = $0 } }
                        .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { BarTrial.frame = $0 }
""")
