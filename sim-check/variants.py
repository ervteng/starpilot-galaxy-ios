import pathlib, sys
p = pathlib.Path(sys.argv[1]) / "GalaxyBluetooth/CompanionChrome.swift"
s = p.read_text()
def r(a, b):
    global s
    assert s.count(a) == 1, (s.count(a), a); s = s.replace(a, b)
r("struct AppBottomBar: View {\n", """enum Why { static let n = Int(ProcessInfo.processInfo.environment["WHY"] ?? "0") ?? 0; static func on(_ v: Int) -> Bool { n == v || n == 99 } }
extension View {
    @ViewBuilder func why<V: View>(_ v: Int, _ change: (Self) -> V) -> some View { if Why.on(v) { self } else { change(self) } }
}

struct AppBottomBar: View {
""")
r("""        let windows = UIApplication.shared.connectedScenes""", """        if Why.on(1) { return 4 }
        let windows = UIApplication.shared.connectedScenes""")
r("""        let layout = vertical ? AnyLayout(VStackLayout(spacing: 2)) : AnyLayout(HStackLayout(spacing: 2))
        layout {
            ForEach""", """        let _ = NSLog("WHY body n=%d current=%@ vertical=%d sections=%d", Why.n, current.rawValue, vertical ? 1 : 0, page.sections.count)
        return Group {
            if Why.on(2) { HStack(spacing: 2) { buttons } }
            else {
                let layout = vertical ? AnyLayout(VStackLayout(spacing: 2)) : AnyLayout(HStackLayout(spacing: 2))
                layout { buttons }
            }
        }
        .why(3) { $0.animation(reduceMotion ? nil : CompanionMotion.selection, value: current) }
        .padding(4)
        .why(4) { $0.modifier(FloatingGalaxyGlass()) }
        .frame(maxWidth: 560)
        .padding(.horizontal, vertical ? 6 : 14).padding(.top, 4).padding(.bottom, vertical ? 4 : bottomPadding)
        .frame(maxWidth: .infinity)
    }

    @ViewBuilder private var buttons: some View {
            ForEach""")
r("""                    if opensSections {
                        Menu""", """                    if opensSections && !Why.on(5) {
                        Menu""")
r("""                .buttonStyle(CompanionPressStyle())
                .accessibilityLabel(Text(LocalizedStringKey(item.title)))""", """                .why(6) { $0.buttonStyle(CompanionPressStyle()) }
                .accessibilityLabel(Text(LocalizedStringKey(item.title)))""")
r("""            }
        }
        .animation(reduceMotion ? nil : CompanionMotion.selection, value: current)
        .padding(4)
        .modifier(FloatingGalaxyGlass())
        .frame(maxWidth: 560)
        .padding(.horizontal, vertical ? 6 : 14).padding(.top, 4).padding(.bottom, vertical ? 4 : bottomPadding)
        .frame(maxWidth: .infinity)
    }
""", """            }
    }
""")
r("""TabSelectionCapsule().matchedGeometryEffect(id: "activeTab", in: selection)""", """if Why.on(7) { TabSelectionCapsule() } else { TabSelectionCapsule().matchedGeometryEffect(id: "activeTab", in: selection) }""")
r(".glassEffect(.regular.tint(.purple.opacity(0.08)).interactive(), in: shape)", ".glassEffect(Why.on(8) ? Glass.regular.tint(.purple.opacity(0.08)) : Glass.regular.tint(.purple.opacity(0.08)).interactive(), in: shape)")
p.write_text(s)
q = p.parent / "GalaxyRootView.swift"; s = q.read_text()
r(""".onGeometryChange(for: CGFloat.self) { $0.size.height } action: { if sideStrip == nil { barHeight = $0 } }""", """.onGeometryChange(for: CGFloat.self) { $0.size.height } action: { if sideStrip == nil && !Why.on(9) { barHeight = $0 } }""")
r("""    private var chrome: some View {
        rootContent
""", """    private var chrome: some View {
        let _ = NSLog("WHY root current=%@ page=%@ side=%d", currentBarItem.rawValue, page.rawValue, sideStrip == nil ? 0 : 1)
        return rootContent
""")
q.write_text(s)
