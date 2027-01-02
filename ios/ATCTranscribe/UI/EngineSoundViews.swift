import SwiftUI

/// The warnings that a full-screen page has to show itself, because it covers those of the main screen: a storm ahead, and the engine.
/// Also where the engine is on the page: iOS plays no alert sound while the microphone is open.
struct PageWarnings: View {
    /// The notice that the page is about.
    var except: EngineMoment.ID?

    var body: some View {
        VStack(spacing: 0) {
            ConvectiveAlertStrip()
            EngineFlightBanner(onPageAbout: except)
        }
    }
}

extension View {
    /// For a sheet that may be open in flight: on a phone it covers the banner of the main screen, and on an iPad nobody can tap that one as long as
    /// the sheet is open, although it stays in sight. Not on a page that has `PageWarnings`, and not around one. `isShown`: false where nothing is
    /// in the way, such as a popover on an iPad.
    func showsEngineBanner(isShown: Bool = true) -> some View {
        safeAreaInset(edge: .bottom, spacing: 0) { EngineFlightBanner(onPageAbout: nil, isShown: isShown) }
    }

    /// For the main screen, whose own banner lies behind the keyboard while the pilot types. This one rides on the keyboard.
    func showsEngineBannerOnKeyboard() -> some View { modifier(EngineBannerOnKeyboard()) }
}

private struct EngineBannerOnKeyboard: ViewModifier {
    @State private var isKeyboardUp = false

    func body(content: Content) -> some View {
        content
            .overlay(alignment: .bottom) { EngineFlightBanner(isShown: isKeyboardUp) }
            .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillShowNotification)) { isKeyboardUp = Self.covers($0) }
            .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillHideNotification)) { _ in isKeyboardUp = false }
    }

    /// Under a hardware keyboard only a low bar comes up, and the banner of the main screen stays in sight.
    private static func covers(_ n: Notification) -> Bool {
        ((n.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? NSValue)?.cgRectValue.height ?? 0) > 150
    }
}

/// What listening in flight has to say. Rides in the bottom inset beside the other banners, in every full-screen page that covers
/// them (`PageWarnings`), and in the sheets (`showsEngineBanner`). It renders nothing when there is nothing to say. By day neither red nor
/// amber: those mean that something is known to be wrong, and here only a sound changed. In Night everything is red, and there only the
/// words tell it from a storm.
///
/// It follows the flight monitor and not the listener, which publishes twice a second.
struct EngineFlightBanner: View {
    @EnvironmentObject var model: AppModel
    @ObservedObject private var flight = EngineListener.shared.flight
    @State private var showing: Shown?
    /// On a page that covers the main screen, and the notice that the page is about, if it is about one.
    private let isOnPage: Bool
    private let about: EngineMoment.ID?
    /// Only its content comes and goes with this. The view stays, or the page that it has opened would close.
    private let isShown: Bool

    init(isShown: Bool = true) { isOnPage = false; about = nil; self.isShown = isShown }
    init(onPageAbout about: EngineMoment.ID?, isShown: Bool = true) { isOnPage = true; self.about = about; self.isShown = isShown }

    private enum Shown: Identifiable {
        case moment(EngineMoment, EngineFlightReport), report(EngineFlightReport)
        var id: UUID {
            switch self {
            case .moment(let m, _): return m.id
            case .report(let r): return r.id
            }
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            if Features.engineListener, isShown, let banner = flight.banner, belongsHere(banner) { content(banner, model.palette) }
        }
        // On the stack, which is always there: a page that is open stays open when its banner goes.
        .fullScreenCover(item: $showing) { sheet($0).environmentObject(model) }
    }

    /// A page does not say twice what it is about. And what an earlier flight left behind waits for the main screen: under the page of another
    /// flight it reads as if it belonged to that one.
    private func belongsHere(_ banner: EngineFlightMonitor.Banner) -> Bool {
        switch banner {
        case .notice(let m): return m.id != about
        case .landed: return !isOnPage
        case .silent: return true
        }
    }

    @ViewBuilder private func sheet(_ s: Shown) -> some View {
        switch s {
        case .moment(let m, let r): EnginePage { EngineMomentContent(moment: m, report: r, isNow: true) }
        case .report(let r): EnginePage { EngineFlightContent(report: r) }
        }
    }

    @ViewBuilder private func content(_ banner: EngineFlightMonitor.Banner, _ p: Palette) -> some View {
        switch banner {
        case .notice(let m):
            strip(EngineFlightWords.headline(m), EngineFlightWords.detail(m, flight.report(with: m)?.engine ?? PowerplantSpec())
                  + " " + EngineFlightWords.time(m.date), p) {
                // Far from OK: who mutes by mistake hears of nothing more.
                button("Mute for this flight", "engine-notice-mute", p) { flight.muteThisFlight() }
            } trailing: {
                button("What to do", "engine-notice-why", p) { if let r = flight.report(with: m) { showing = .moment(m, r) } }
                button("OK", "engine-notice-ok", p) { flight.closeBanner() }
            }
        case .landed(let r):
            strip(EngineFlightWords.landed(r), EngineFlightWords.which(r), p) {} trailing: {
                button("Show", "engine-notice-show", p) { showing = .report(r) }
                button("OK", "engine-notice-ok", p) { flight.closeBanner() }
            }
        case .silent(let why):
            strip(EngineFlightWords.headline(why), EngineFlightWords.reason(why), p) {} trailing: {
                button("OK", "engine-notice-ok", p) { flight.closeBanner() }
            }
        }
    }

    private func strip(_ headline: String, _ detail: String, _ p: Palette, @ViewBuilder _ leading: () -> some View,
                       @ViewBuilder trailing: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Image(systemName: "waveform").font(.dsHeadline).foregroundStyle(p.accent).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(headline).font(EngineType.isLarge ? .title3.weight(.semibold) : .dsHeadline).foregroundStyle(p.text)
                        .accessibilityIdentifier("engine-notice-headline")
                    Text(detail).font(EngineType.reading).foregroundStyle(p.text)
                        .accessibilityIdentifier("engine-notice-detail")
                }
                .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
            }
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 24) { leading(); Spacer(minLength: 0); trailing() }
                VStack(alignment: .leading, spacing: 0) { HStack(spacing: 24) { Spacer(minLength: 0); trailing() }; leading() }
            }
        }
        .padding(.horizontal, 14).padding(.top, 9).padding(.bottom, 2)
        .background(p.surface)
        .overlay(alignment: .top) { Rectangle().fill(p.accent).frame(height: 2).ignoresSafeArea(.container, edges: .horizontal) }
        .dynamicTypeSize(...DynamicTypeSize.accessibility1)         // it cannot scroll, and the map needs the room
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("engine-notice")
    }

    /// Tall enough to hit in a shaking cockpit.
    private func button(_ title: String, _ id: String, _ p: Palette, _ act: @escaping () -> Void) -> some View {
        Button { Haptics.impact(.light); act() } label: {
            Text(title).font(EngineType.strong).foregroundStyle(p.accent).padding(.horizontal, 4).frame(minHeight: 44).contentShape(Rectangle())
        }
        .buttonStyle(.plainHaptic)
        .accessibilityIdentifier(id)
    }
}

/// The hangar's engine-sound card: a mag check and the sound screen per aircraft that has engine details, and the way to the test runs in
/// a test build. Absent from a build without the engine-listener gate.
struct EngineSoundHangarCard: View {
    @EnvironmentObject var model: AppModel
    @State private var checking: AircraftProfile?
    @State private var watching: AircraftProfile?

    var body: some View {
        let p = model.palette
        let described = model.aircraftProfiles.filter(\.canListenToEngine)
        Card(title: "Engine sound") {
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    BetaBadge(palette: p)
                    Text("A second opinion on the mag check. Your tach and your POH decide.")
                        .font(.dsLabel).foregroundStyle(p.text).fixedSize(horizontal: false, vertical: true)
                }
                if described.isEmpty {
                    Text("Add \"Engine & prop\" details to an airplane to check its mags by ear.")
                        .font(.dsLabelS).foregroundStyle(p.textDim)
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    Text(Self.micLine)
                        .font(.dsLabelS).foregroundStyle(p.textDim)
                        .fixedSize(horizontal: false, vertical: true)
                    ForEach(described) { a in aircraftRow(a, p) }
                }
                if Features.engineRecorder { testLink(p) }
            }
        }
        .fullScreenCover(item: $checking) { a in
            MagCheckSheet(aircraft: a).environmentObject(model)
        }
        .background(EmptyView().fullScreenCover(item: $watching) { a in
            EngineSoundSheet(aircraft: a).environmentObject(model)
        })
    }

    private static let micLine = "Here the microphone is on only while one of these screens is open. "
        + (Features.engineRecorder ? "Nothing is sent, and only the runs under Engine test are recorded."
           : "Nothing is recorded or sent.")

    private func testLink(_ p: Palette) -> some View {
        NavigationLink { EngineTestView().showsEngineBanner().environmentObject(model) } label: {
            EngineLinkLabel(title: "Engine test", detail: "Help to make this better: recorded runs at your airplane, step by step.", palette: p)
        }
        .buttonStyle(.plainHaptic)
        .accessibilityIdentifier("engine-test-open")
    }

    /// For large text the buttons stand under the name, and under each other.
    private func aircraftRow(_ a: AircraftProfile, _ p: Palette) -> some View {
        let name = Text(a.callsign.isEmpty ? a.type : a.callsign).font(.callout.weight(.semibold).monospaced()).foregroundStyle(p.text)
        return ViewThatFits(in: .horizontal) {
            HStack(spacing: 10) { name; Spacer(minLength: 4); openButtons(a, p) }
            VStack(alignment: .leading, spacing: 0) { name; HStack(spacing: 10) { openButtons(a, p) } }
            VStack(alignment: .leading, spacing: 0) { name; openButtons(a, p) }
        }
    }

    @ViewBuilder private func openButtons(_ a: AircraftProfile, _ p: Palette) -> some View {
        openButton("Sound", "engine-sound-open", p) { watching = a }
        if a.powerplant?.hasMags == true && !model.isMovingFast { openButton("Mag check", "engine-sound-magcheck", p) { checking = a } }
    }

    /// Tall enough to hit in a shaking cockpit.
    private func openButton(_ title: String, _ id: String, _ p: Palette, open: @escaping () -> Void) -> some View {
        Button {
            Haptics.impact(.light)
            open()
        } label: {
            Text(title).font(.dsLabelBold).foregroundStyle(p.accent)
                .padding(.horizontal, 6).frame(minHeight: 44).contentShape(Rectangle())
        }
        .buttonStyle(.plainHaptic)
        .accessibilityIdentifier(id)
    }
}

/// A row that leads to another page.
struct EngineLinkLabel: View {
    let title: String
    let detail: String
    let palette: Palette

    var body: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.callout.weight(.semibold)).foregroundStyle(palette.accent)
                Text(detail).font(.dsLabel).foregroundStyle(palette.text)
            }
            .multilineTextAlignment(.leading)
            Spacer()
            Image(systemName: "chevron.right").foregroundStyle(palette.accent)
        }
        .frame(minHeight: 44).contentShape(Rectangle())
    }
}

/// The hangar's card for listening in flight: the switch, what it is doing now, and the way to the flights. Only in a build that listens
/// in flight.
struct EngineFlightHangarCard: View {
    @EnvironmentObject var model: AppModel
    @ObservedObject private var listener = EngineListener.shared
    @ObservedObject private var flight = EngineListener.shared.flight

    /// With an airplane that has engine details. And without one while listening is on or there are flights, because nowhere else can the pilot switch it
    /// off or delete them.
    private var isNeeded: Bool {
        Features.engineListener && Features.engineInFlightListening
            && (flight.mode != .off || !flight.reports.isEmpty || model.aircraftProfiles.contains(where: \.canListenToEngine))
    }

    var body: some View {
        if isNeeded {
            let p = model.palette
            Card(title: "Engine in flight") {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        BetaBadge(palette: p)
                        Text("Listens for an engine that starts to run differently. Your gauges and your POH decide.")
                            .font(.dsLabel).foregroundStyle(p.text).fixedSize(horizontal: false, vertical: true)
                    }
                    Text(EngineFlightWords.bounds(isTest: Features.engineRecorder))
                        .font(.dsLabel).foregroundStyle(p.text).fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("engine-flight-bounds")
                    VStack(spacing: 0) { ForEach(EngineFlightMode.allCases) { choice($0, p) } }
                    if flight.mode != .off {
                        Text(now).font(.dsLabelBold).foregroundStyle(p.text).fixedSize(horizontal: false, vertical: true)
                            .accessibilityIdentifier("engine-flight-stage")
                        MicrophoneSettingsButton(id: "engine-flight-microphone")
                        EngineUnmuteButton(palette: p)
                    }
                    if let special = model.engineListenerAircraft?.powerplant.flatMap(EngineFlightWords.special) {
                        Text(special).font(.dsLabel).foregroundStyle(p.text).fixedSize(horizontal: false, vertical: true)
                            .accessibilityIdentifier("engine-flight-special")
                    }
                    Text(EngineFlightWords.conditions(keepsNumbers: Features.engineRecorder))
                        .font(.dsLabelS).foregroundStyle(p.textDim).fixedSize(horizontal: false, vertical: true)
                    if flight.isDiskFull { Text(EngineFlightWords.diskFull).font(.dsLabel).foregroundStyle(p.warn) }
                    if !flight.reports.isEmpty {
                        NavigationLink { EngineFlightsView().environmentObject(model) } label: {
                            EngineLinkLabel(title: "Flights", detail: EngineFlightWords.count(flight.reports.filter { !flight.isUnderWay($0) },
                                                                                              isOneUnderWay: flight.reports.contains(where: flight.isUnderWay)), palette: p)
                        }
                        .buttonStyle(.plainHaptic)
                        .accessibilityIdentifier("engine-flights-open")
                    }
                }
            }
            .onAppear {
                flight.loadReports()
                listener.askForMicrophone()
            }
        }
    }

    private func choice(_ m: EngineFlightMode, _ p: Palette) -> some View {
        let isOn = flight.mode == m
        return Button { Haptics.impact(.light); listener.setFlightMode(m) } label: {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Image(systemName: isOn ? "largecircle.fill.circle" : "circle").foregroundStyle(isOn ? p.accent : p.textDim)
                VStack(alignment: .leading, spacing: 1) {
                    Text(EngineFlightWords.title(m)).font(.callout.weight(isOn ? .semibold : .regular)).foregroundStyle(p.text)
                    Text(EngineFlightWords.about(m)).font(.dsLabelS).foregroundStyle(p.textDim)
                }
                .multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
            }
            .padding(.vertical, 6).frame(minHeight: 44).contentShape(Rectangle())
        }
        .buttonStyle(.plainHaptic)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(isOn ? [.isButton, .isSelected] : .isButton)
        .accessibilityIdentifier("engine-flight-\(m.rawValue)")
    }

    /// What it does now, or what stands in its way. That comes first: a pilot who counts on it must not find out in the air.
    private var now: String {
        if MicrophoneSettingsButton.isRefused { return EngineFlightWords.noMicrophone }
        // Before the airplane of the flight plan: a pilot can clear the plan in flight, and the watch goes on.
        if flight.isWatching, let stage = flight.stage, let r = flight.current { return r.title + ": " + EngineFlightWords.now(stage, listener.status) }
        guard let a = model.engineListenerFiled ?? flight.flying ?? model.engineListenerOnly else { return EngineFlightWords.noAirplane }
        let name = (a.callsign.isEmpty ? a.type : a.callsign) + ": "
        if let why = EngineFlightMonitor.obstacle(to: a) { return name + EngineFlightWords.obstacle(why) }
        if let why = listener.obstacle { return name + EngineFlightWords.obstacle(why) }
        return name + EngineFlightWords.beginsByItself + (model.engineListenerConditions.groundKt == nil ? " " + EngineFlightWords.noSpeed : "")
    }
}

/// While the flight is muted: that it is, and the way back. Nothing else tells a pilot who hit Mute by mistake.
struct EngineUnmuteButton: View {
    @ObservedObject private var flight = EngineListener.shared.flight
    let palette: Palette

    var body: some View {
        if flight.isMuted {
            VStack(alignment: .leading, spacing: 0) {
                Text(EngineFlightWords.muted).font(EngineType.strong).foregroundStyle(palette.warn).accessibilityIdentifier("engine-flight-muted")
                Button("Warn me again") { Haptics.impact(.light); flight.muteThisFlight(false) }
                    .font(EngineType.strong).foregroundStyle(palette.accent).frame(minHeight: 44).accessibilityIdentifier("engine-flight-unmute")
            }
        }
    }
}
