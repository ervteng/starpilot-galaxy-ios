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
}

struct AppBottomBar: View {
""")
patch("CompanionChrome.swift", "        let layout = vertical ? AnyLayout", "        let _ = (BarTrial.bodies += 1)\n        let layout = vertical ? AnyLayout")
patch("CompanionChrome.swift", "            if item == current { TabSelectionCapsule().matchedGeometryEffect(id: \"activeTab\", in: selection) }",
      "            if item == current { if BarTrial.n == 4 { TabSelectionCapsule() } else { TabSelectionCapsule().matchedGeometryEffect(id: \"activeTab\", in: selection) } }")
patch("CompanionChrome.swift", "            if reduceTransparency {\n", "            if reduceTransparency || BarTrial.n == 2 {\n")
patch("GalaxyRootView.swift", "    private var showsBar: Bool { !editorFocused && (sideStrip != nil || !keyboardVisible) }",
      "    private var showsBar: Bool { !editorFocused && (sideStrip != nil || !keyboardVisible || BarTrial.n == 3) }")
patch("GalaxyRootView.swift", "                        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { if sideStrip == nil { barHeight = $0 } }\n",
      """                        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { if sideStrip == nil && BarTrial.n != 5 { barHeight = $0 } }
                        .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { BarTrial.frame = $0 }
                        .id(BarTrial.n == 1 && sideStrip != nil)
""")
