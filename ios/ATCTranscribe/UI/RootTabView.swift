import SwiftUI
import Combine

/// The app's top-level tabs (a ForeFlight-style bottom bar), left → right.
enum RootTab: String, Hashable, CaseIterable { case transcript, map, plates, airports, notes, logbook, wx }

/// Root view: a ForeFlight-style bottom tab bar under two full-screen tabs — "Map" (the existing
/// console: transcript, flight plan, floating widgets, live audio) and "Plates" (a searchable FAA
/// chart browser). Both tabs stay alive at once (opacity/hit-test switch, not a teardown) so leaving
/// the map to browse a plate never stops the live session or rebuilds the map. The bar is inset via
/// `safeAreaInset`, so each tab's own controls sit above it while the map stays full-bleed behind it.
///
/// A native `TabView` puts its bar at the TOP on iPad (a segmented pill), which is not what a cockpit
/// EFB wants — hence the hand-rolled bottom bar, matching ForeFlight's page tabs.
struct RootTabView: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        ZStack {
            // The map/console stays alive at all times (never stop the live session or rebuild the map).
            ConsoleView()
                .opacity(model.selectedTab == .map ? 1 : 0)
                .allowsHitTesting(model.selectedTab == .map)
                .accessibilityHidden(model.selectedTab != .map)

            PlatesTabView()
                .opacity(model.selectedTab == .plates ? 1 : 0)
                .allowsHitTesting(model.selectedTab == .plates)
                .accessibilityHidden(model.selectedTab != .plates)

            // Transcript + Notes render their heavy content only while selected (self-gated) so they
            // cost nothing behind the map — keeps launch cool and memory low.
            TranscriptTabView()
                .opacity(model.selectedTab == .transcript ? 1 : 0)
                .allowsHitTesting(model.selectedTab == .transcript)
                .accessibilityHidden(model.selectedTab != .transcript)

            AirportsTabView()
                .opacity(model.selectedTab == .airports ? 1 : 0)
                .allowsHitTesting(model.selectedTab == .airports)
                .accessibilityHidden(model.selectedTab != .airports)

            NotesTabView()
                .opacity(model.selectedTab == .notes ? 1 : 0)
                .allowsHitTesting(model.selectedTab == .notes)
                .accessibilityHidden(model.selectedTab != .notes)

            LogbookTabView()
                .opacity(model.selectedTab == .logbook ? 1 : 0)
                .allowsHitTesting(model.selectedTab == .logbook)
                .accessibilityHidden(model.selectedTab != .logbook)

            WXTabView()
                .opacity(model.selectedTab == .wx ? 1 : 0)
                .allowsHitTesting(model.selectedTab == .wx)
                .accessibilityHidden(model.selectedTab != .wx)
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            // The live GPS bar (when toggled) rides in the SAME bottom inset as the tab bar, just above it —
            // guaranteeing it reserves space and never overlaps the map's bottom widgets or the tab bar.
            VStack(spacing: 0) {
                // First, so nothing below it pushes it off. The Map shows its own (see ConsoleView).
                if model.selectedTab != .map { ConvectiveAlertStrip() }
                // Expired navigation data that looks authoritative is the failure this whole app is
                // designed against, so the notice rides in the same always-visible inset as the tab bar
                // rather than waiting to be found in Settings. It renders nothing when all is current.
                DataCurrencyBanner { model.showSettings = true }
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                FlightPackBanner(packer: model.flightPacker, palette: model.palette) { model.showFlightBag = true }
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                // A planned flight in a fixed-wing aircraft with no turn-back number of the pilot's own.
                TurnbackPromptBanner()
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                // What was heard about the engine in flight. Nothing without the engine-listener gate, or without a notice.
                EngineFlightBanner()
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                if model.showGPSBar {
                    GPSBottomBar().transition(.move(edge: .bottom).combined(with: .opacity))
                }
                BottomTabBar(selection: $model.selectedTab, palette: model.palette)
            }
            // Just above the bars, over the map. An overlay, so the map does not change size as it comes and goes.
            // The zero height, filled from its bottom edge, is what lifts it clear: an alignment guide here is ignored,
            // and the label then covered the GPS signal and altitude.
            .overlay(alignment: .topLeading) {
                ZStack {
                    if model.selectedTab == .map { OverviewChartNotice(palette: model.palette) }
                }
                .padding(.leading, 12).padding(.bottom, 8)
                .frame(height: 0, alignment: .bottom)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
            ChartLibrary.shared.rollIfInForce()        // a pre-loaded cycle takes over without any signal
        }
        .sheet(isPresented: $model.showFlightBag) {
            FlightBagView(bag: model.plateBag, currentAirport: nil).environmentObject(model)
        }
        .modifier(FullChartOfferAlert())
        .task { model.refreshDataCurrency() }
        .onReceive(ChartLibrary.shared.$packRevision.dropFirst().debounce(for: .milliseconds(500), scheduler: RunLoop.main)) { _ in
            model.refreshDataCurrency()
        }
        .ignoresSafeArea(.keyboard, edges: .bottom)   // the bar stays pinned; the search keyboard covers it
        .showsEngineBannerOnKeyboard()
        .tint(model.palette.accent)
        .preferredColorScheme(model.theme.colorScheme)
        .animation(.easeInOut(duration: 0.15), value: model.selectedTab)
        .animation(.easeInOut(duration: 0.2), value: model.showGPSBar)
    }
}

/// Says so when the chart in the middle of the map is the overview built into the app, with its cycle, and in red
/// once that has expired. It looks like any other chart, so nothing else on screen gives it away.
private struct OverviewChartNotice: View {
    @ObservedObject private var library = ChartLibrary.shared
    let palette: Palette

    var body: some View {
        if let o = library.overview {
            Label(o.text, systemImage: o.isCurrent ? "map" : "exclamationmark.triangle.fill")
                .font(.dsLabelSBold)
                .foregroundStyle(o.isCurrent ? palette.text : .white)
                .padding(.horizontal, 10).padding(.vertical, 5)
                .background(Capsule().fill(o.isCurrent ? palette.overlay : palette.bad))
                .fixedSize()
                .allowsHitTesting(false)               // read-only: never take a tap from the map
                .accessibilityIdentifier("overview-chart-notice")
        }
    }
}

/// The bottom bar itself: two equal-width items, each an icon over a label, tinted with the accent when
/// active. The surface color bleeds into the home-indicator area (the background layer ignores the
/// bottom safe area) so no map peeks below the bar.
private struct BottomTabBar: View {
    @Binding var selection: RootTab
    let palette: Palette

    var body: some View {
        HStack(spacing: 0) {
            // Angular / geometric glyphs (per feedback — less round).
            // Bar membership is owned HERE, not by RootTab.allCases (which is never referenced) — so
            // this single line is the tab's presence. The enum case stays: its raw value is load-bearing
            // for `--start-tab`, and removing it would change a Codable-adjacent contract for no gain.
            if Features.transcription {
                item(.transcript, icon: "list.bullet.rectangle.fill", label: "Transcript")
            }
            item(.map, icon: "map.fill", label: "Map")
            item(.plates, icon: "books.vertical.fill", label: "Plates")
            item(.airports, icon: "airplane", label: "Airports")
            item(.notes, icon: "square.and.pencil", label: "Notes")
            item(.wx, icon: "cloud.sun.fill", label: "WX")
            item(.logbook, icon: "book.closed.fill", label: "Logbook")
        }
        .padding(.top, 7)
        .padding(.bottom, 3)
        .frame(maxWidth: .infinity)
        .background(
            palette.surface
                .overlay(alignment: .top) { Rectangle().fill(palette.hairline).frame(height: DS.Stroke.hairline) }
                .ignoresSafeArea(.container, edges: .bottom)
        )
    }

    private func item(_ tab: RootTab, icon: String, label: String) -> some View {
        let active = selection == tab
        return Button {
            if selection != tab { Haptics.impact(.light) }
            selection = tab
        } label: {
            VStack(spacing: 3) {
                Image(systemName: icon).font(.system(size: 22))
                Text(label).dsCapsLabel()
            }
            .foregroundStyle(active ? palette.accent : palette.textDim)
            .frame(maxWidth: .infinity)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plainHaptic)
        .accessibilityIdentifier("tab-\(tab.rawValue)")
        .accessibilityAddTraits(active ? [.isButton, .isSelected] : .isButton)
    }
}
