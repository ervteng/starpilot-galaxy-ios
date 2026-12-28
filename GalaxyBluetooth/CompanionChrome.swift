import SwiftUI
import QuartzCore
import CoreImage
import Network
import MapKit
import CoreBluetooth
import StoreKit

private struct ReduceGalacticalMotionKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    var reduceGalacticalMotion: Bool {
        get { self[ReduceGalacticalMotionKey.self] }
        set { self[ReduceGalacticalMotionKey.self] = newValue }
    }
}

enum CompanionMotion {
    static let selection = Animation.spring(duration: 0.29, bounce: 0.08)
}

struct CompanionPressStyle: ButtonStyle {
    @Environment(\.reduceGalacticalMotion) private var reduceMotion
    @Environment(\.isEnabled) private var enabled

    func makeBody(configuration: Configuration) -> some View {
        let pressed = enabled && configuration.isPressed
        configuration.label
            .scaleEffect(pressed && !reduceMotion ? 0.955 : 1)
            .opacity(pressed ? 0.82 : 1)
            .animation(reduceMotion ? nil : (pressed ? .easeOut(duration: 0.08) : CompanionMotion.selection),
                       value: pressed)
            .contentShape(Rectangle())
    }
}

private struct TabSelectionCapsule: View {
    var body: some View {
        Capsule().fill(Color(red: 0.39, green: 0.23, blue: 0.63))
            .overlay(Capsule().strokeBorder(.white.opacity(0.19), lineWidth: 0.75))
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}

enum AppBarItem: String, CaseIterable, Identifiable {
    case home, map, settings, routes, more
    var id: String { rawValue }
    var title: String {
        switch self {
        case .home: "Home"
        case .map: "Map"
        case .settings: "Settings"
        case .routes: "Routes"
        case .more: "More"
        }
    }
    var icon: String {
        switch self {
        case .home: "house.fill"
        case .map: "location.fill"
        case .settings: "switch.2"
        case .routes: "film.stack"
        case .more: "ellipsis"
        }
    }
    static func visible(navigation: Bool) -> [AppBarItem] { allCases.filter { $0 != .map || navigation } }
    static func current(page: CompanionTab, galaxy: [GalaxyBarItem]) -> AppBarItem {
        switch page {
        case .car: return .home
        case .navigation: return .map
        case .galaxy:
            switch galaxy.first(where: { $0.selected })?.id {
            case "home": return .home
            case "toggles": return .settings
            case "routes": return .routes
            default: return .more
            }
        default: return .more
        }
    }
}

struct AppBottomBar: View {
    @Namespace private var selection
    @ObservedObject var page: GalaxyPageDiagnostics
    let items: [AppBarItem]
    let current: AppBarItem
    let select: (AppBarItem) -> Void
    @Environment(\.reduceGalacticalMotion) private var reduceMotion
    @Environment(\.verticalSizeClass) private var verticalSize
    @Environment(\.dynamicTypeSize) private var typeSize
    private var showsLabels: Bool { verticalSize != .compact && !typeSize.isAccessibilitySize }
    private var bottomPadding: CGFloat {
        let windows = UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.keyWindow }
        return (windows.first?.safeAreaInsets.bottom ?? 0) > 30 ? -8 : 4
    }

    var body: some View {
        HStack(spacing: 2) {
            ForEach(items) { item in
                let opensSections = item == .settings && item == current && !page.sections.isEmpty
                Group {
                    if opensSections {
                        Menu { GalaxySectionItems(page: page) } label: { label(item, opensSections: true) }.menuOrder(.fixed)
                    } else {
                        Button { select(item) } label: { label(item, opensSections: false) }
                    }
                }
                .buttonStyle(CompanionPressStyle())
                .accessibilityLabel(Text(LocalizedStringKey(item.title)))
                .accessibilityIdentifier("main-tab-" + item.rawValue)
                .accessibilityAddTraits(item == current ? .isSelected : [])
            }
        }
        .animation(reduceMotion ? nil : CompanionMotion.selection, value: current)
        .padding(4)
        .modifier(FloatingGalaxyGlass())
        .frame(maxWidth: 560)
        .padding(.horizontal, 14).padding(.top, 4).padding(.bottom, bottomPadding)
        .frame(maxWidth: .infinity)
    }

    private func label(_ item: AppBarItem, opensSections: Bool) -> some View {
        VStack(spacing: 3) {
            Image(systemName: item.icon).font(.system(size: 17, weight: .semibold)).frame(height: 20)
            if showsLabels {
                HStack(spacing: 3) {
                    Text(LocalizedStringKey(item.title)).font(.caption2.weight(.semibold)).lineLimit(1).minimumScaleFactor(0.75)
                    if opensSections { Image(systemName: "chevron.up").font(.system(size: 8, weight: .bold)).accessibilityHidden(true) }
                }
            }
        }
        .foregroundStyle(item == current ? Color.white : Color.primary.opacity(0.75))
        .frame(maxWidth: .infinity, minHeight: showsLabels ? 46 : 44)
        .background {
            if item == current { TabSelectionCapsule().matchedGeometryEffect(id: "activeTab", in: selection) }
        }
        .contentShape(Rectangle())
    }
}

struct GalaxySectionItems: View {
    @ObservedObject var page: GalaxyPageDiagnostics

    var body: some View {
        ForEach(page.sections) { section in
            Button { page.activate(section) } label: {
                if section.selected { Label { Text(verbatim: section.label) } icon: { Image(systemName: "checkmark") } }
                else { Text(verbatim: section.label) }
            }.disabled(section.disabled).accessibilityIdentifier("galaxy-" + section.id)
        }
    }
}

/// Displays the selected verified transport, not Wi-Fi availability or a saved address.
struct CompactConnectionStatus: View {
    @ObservedObject var model: AppModel
    @ObservedObject private var bluetooth: BluetoothTransport
    @ObservedObject private var lan: LANTransport
    @ObservedObject private var tunnel: TunnelTransport
    let openSettings: () -> Void
    var compact: Bool
    var nativeToolbar: Bool

    init(model: AppModel, compact: Bool = false, nativeToolbar: Bool = false, openSettings: @escaping () -> Void) {
        self.model = model
        self.compact = compact
        self.nativeToolbar = nativeToolbar
        bluetooth = model.bluetooth
        lan = model.lan
        tunnel = model.tunnel
        self.openSettings = openSettings
    }

    private var label: String {
        switch model.transport.selectedRoute {
        case .bluetooth: return "Bluetooth"
        case .lan: return lan.endpoint?.host ?? "Local Wi-Fi"
        // Tunnel links may contain private access codes. Never display the link here.
        case .tunnel: return "Tunnel"
        case nil: return bluetooth.connecting || bluetooth.isScanning ? "Connecting…" : "Disconnected"
        }
    }
    private var tint: Color {
        model.transport.connected ? .green : bluetooth.connecting || bluetooth.isScanning ? .orange : .secondary
    }
    var body: some View {
        if nativeToolbar {
            Button(action: openSettings) {
                Label("Connection: " + label, systemImage: "circle.fill")
            }
            .tint(tint)
            .accessibilityLabel("Connection settings")
            .accessibilityValue(model.transport.connected ? "Connected via " + label : label)
            .accessibilityIdentifier("bluetooth-connection-status")
        } else {
            Button(action: openSettings) {
                HStack(spacing: compact ? 0 : 7) {
                    Circle().fill(tint).frame(width: 7, height: 7)
                    Text(label).font(.system(size: 13, weight: .medium))
                        .monospacedDigit().lineLimit(1).truncationMode(.middle)
                        .frame(width: compact ? 0 : nil).opacity(compact ? 0 : 1)
                        .clipped()
                }
                .foregroundStyle(.primary)
                .padding(.horizontal, 12).frame(height: 44)
                .background {
                    Capsule().fill(.regularMaterial).opacity(compact ? 0 : 1)
                }
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Connection settings")
            .accessibilityValue(model.transport.connected ? "Connected via " + label : label)
            .accessibilityIdentifier("bluetooth-connection-status")
        }
    }
}

struct FloatingGalaxyGlass: ViewModifier {
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorScheme) private var scheme

    func body(content: Content) -> some View {
        let shape = Capsule()
        Group {
            if reduceTransparency {
                content.background(Color(uiColor: .secondarySystemBackground), in: shape)
            } else if #available(iOS 26.0, *) {
                content.glassEffect(.regular.tint(.purple.opacity(0.08)).interactive(), in: shape)
            } else {
                content.background(.thinMaterial, in: shape)
            }
        }
        .overlay {
            shape.strokeBorder(
                LinearGradient(stops: [
                    .init(color: .white.opacity(scheme == .dark ? 0.6 : 0.85), location: 0),
                    .init(color: .white.opacity(0.12), location: 0.35),
                    .init(color: .purple.opacity(0.19), location: 0.7),
                    .init(color: .white.opacity(0.55), location: 1)
                ], startPoint: .topLeading, endPoint: .bottomTrailing), lineWidth: 1.25
            ).allowsHitTesting(false).accessibilityHidden(true)
        }
        .shadow(color: .black.opacity(scheme == .dark ? 0.22 : 0.10), radius: 6, y: 2)
    }
}


/// The system owns placement and safe-area reservation, including Duo's side rail.
@available(iOS 27.1, *)
struct AdaptiveCompanionChrome<Content: View>: View {
    @ObservedObject var model: AppModel
    let current: AppBarItem
    let select: (AppBarItem) -> Void
    @ViewBuilder var content: () -> Content
    var body: some View {
        NavigationStack {
            AdaptiveCompanionLayout(model: model, current: current, select: select, content: content)
        }
    }
}

struct CompanionWebSafeArea: ViewModifier {
    let fillsBottom: Bool
    @Environment(\.companionVerticalBar) private var verticalBar
    func body(content: Content) -> some View {
        content.ignoresSafeArea(.container, edges: verticalBar ? [.top, .bottom] : fillsBottom ? .bottom : [])
    }
}

private struct CompanionVerticalBarKey: EnvironmentKey {
    static let defaultValue = false
}
private extension EnvironmentValues {
    var companionVerticalBar: Bool {
        get { self[CompanionVerticalBarKey.self] }
        set { self[CompanionVerticalBarKey.self] = newValue }
    }
}
/// The selection is part of the identity because the system rail can keep a reused button's old tint.
private struct AdaptiveBarEntry: Identifiable {
    let item: AppBarItem
    let selected: Bool
    var id: String { item.rawValue + (selected ? "-selected" : "") }
}

private struct AdaptiveBarButton: View {
    @ObservedObject var page: GalaxyPageDiagnostics
    let entry: AdaptiveBarEntry
    let select: (AppBarItem) -> Void
    @State private var showingSections = false

    var body: some View {
        Button {
            if entry.item == .settings && entry.selected && !page.sections.isEmpty { showingSections = true }
            else { select(entry.item) }
        } label: {
            Label(LocalizedStringKey(entry.item.title), systemImage: entry.item.icon)
        }
        .tint(entry.selected ? .purple : .primary)
        .accessibilityLabel(Text(LocalizedStringKey(entry.item.title)))
        .accessibilityIdentifier("main-tab-" + entry.item.rawValue)
        .accessibilityAddTraits(entry.selected ? .isSelected : [])
        .popover(isPresented: $showingSections) {
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(page.sections) { section in
                        Button {
                            showingSections = false
                            page.activate(section)
                        } label: {
                            HStack(spacing: 10) {
                                Image(systemName: "checkmark").opacity(section.selected ? 1 : 0).accessibilityHidden(true)
                                Text(verbatim: section.label)
                                Spacer(minLength: 0)
                            }
                            .frame(minHeight: 44).contentShape(Rectangle())
                        }
                        .buttonStyle(.plain).disabled(section.disabled)
                        .accessibilityAddTraits(section.selected ? .isSelected : [])
                        .accessibilityIdentifier("galaxy-" + section.id)
                    }
                }
                .padding(.horizontal, 16).padding(.vertical, 8)
            }
            .frame(width: 250)
            .frame(idealHeight: CGFloat(page.sections.count) * 44 + 16, maxHeight: 520)
            .presentationCompactAdaptation(.popover)
        }
    }
}


@available(iOS 27.1, *)
private struct AdaptiveCompanionLayout<Content: View>: View {
    @ObservedObject private var galaxyPage = AppModel.shared.galaxyPage
    @Environment(\.toolbarVerticalEdge) private var verticalEdge
    @ObservedObject var model: AppModel
    let current: AppBarItem
    let select: (AppBarItem) -> Void
    @ViewBuilder var content: () -> Content
    private var railItems: [AdaptiveBarEntry] {
        AppBarItem.visible(navigation: model.navigationEnabled).map { AdaptiveBarEntry(item: $0, selected: $0 == current) }
    }
    var body: some View {
        content()
            .environment(\.companionVerticalBar, verticalEdge != nil)
            .toolbar {
                ToolbarItemGroup(placement: .topBarLeading) {
                    ForEach(railItems) { entry in
                        AdaptiveBarButton(page: galaxyPage, entry: entry, select: select)
                    }
                }.axisBehavior(.verticalPreferred)
                ToolbarItem(placement: .topBarTrailing) {
                    AdaptiveConnectionStatus(model: model, openSettings: { select(.more) })
                }.axisBehavior(.verticalPreferred)
            }
            .toolbarBackground(.hidden, for: .navigationBar)
            .toolbar(.visible, for: .navigationBar)
            .toolbarVerticalBehavior(.automatic)
    }

}

@available(iOS 27.1, *)
private struct AdaptiveConnectionStatus: View {
    @ObservedObject var model: AppModel
    let openSettings: () -> Void
    @State private var showingConnection = false
    var body: some View {
        CompactConnectionStatus(model: model, nativeToolbar: true) {
            showingConnection = true
        }
        .popover(isPresented: $showingConnection) {
            VStack(spacing: 12) {
                Text("Connection").font(.headline)
                CompactConnectionStatus(model: model) {
                    showingConnection = false
                    openSettings()
                }
                .fixedSize(horizontal: true, vertical: false)
                Button("Connection settings") {
                    showingConnection = false
                    openSettings()
                }
            }
            .padding(20)
            .fixedSize()
            .presentationCompactAdaptation(.popover)
        }
    }
}

/// Fail closed: only the identified Duo hardware/simulator uses the experimental layout.
enum DuoLayout {
    static let isEnabled: Bool = {
        #if targetEnvironment(simulator)
        return ProcessInfo.processInfo.environment["SIMULATOR_MODEL_IDENTIFIER"] == "iPhone19,4"
        #else
        var info = utsname()
        uname(&info)
        let identifier = withUnsafeBytes(of: &info.machine) { bytes in
            String(decoding: bytes.prefix(while: { $0 != 0 }), as: UTF8.self)
        }
        return identifier == "iPhone19,4"
        #endif
    }()
}
