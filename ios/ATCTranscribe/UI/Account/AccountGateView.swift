import CoreLocation
import SwiftUI

/// The account screen at launch, as a layer over the app instead of a screen in place of it.
///
/// From this build an Obelisk account is required, and a device that has not registered one opens on
/// the sign-in screen. `AccountGate` holds the policy and `AccountStore.gateIsOpen` holds the
/// decision. This file is only how that decision is drawn, and the drawing has rules of its own.
///
/// # ⚠️ AN OVERLAY ON THE ROOT, NEVER A COVER AND NEVER A SWAP
///
/// - **Not a `fullScreenCover`.** `UI/ConsoleView.swift` records what an undismissable cover cost
///   this app once: bricked, with no way out but a reinstall. A cover also takes the one
///   presentation slot the What's New sheet and the recovered-flight sheet need.
/// - **Not `if gate { GateView } else { RootTabView }`.** That unmounts the root. The map is torn
///   down and rebuilt, `ConsoleView`'s scenePhase handler stops pausing and resuming GPS, and the
///   `onAppear` in `ATCTranscribeApp` that wires `account.isMovingProvider` may never run, which
///   leaves the store believing the aircraft is always stopped.
///
/// So `RootTabView` stays mounted and running under an opaque overlay. The map keeps its position,
/// the stores keep loading, and GPS keeps answering, which is what the screen above needs in order
/// to know whether the aircraft is moving. While the gate is closed the root takes no touches and is
/// hidden from VoiceOver, so nothing under the sign-in screen can be reached through it.
///
/// No animation is attached here. The gate only ever opens, and when it does the app is simply
/// there.
///
/// # The flight marker
///
/// This modifier also notes, every fifteen seconds and whenever the scene changes phase, whether
/// the aircraft is moving (`AccountGate.FlightMarker`). It does that on every device, gate or no
/// gate, because the launch that needs the answer is the NEXT one: iOS jettisons a backgrounded app
/// in the air as a matter of routine, and the relaunch has to know it was flying before GPS has
/// said anything.
struct AccountGateLayer: ViewModifier {
    @EnvironmentObject var model: AppModel
    @EnvironmentObject var account: AccountStore
    @Environment(\.scenePhase) private var scenePhase

    /// Run once, when the sign-in screen goes away. The gate only ever opens, so this fires at most
    /// once in a launch, and never in a launch where the screen was not shown.
    ///
    /// It exists for what the app says at launch in a message that lasts seven seconds (a record
    /// that could not be read, a flight that could not be recovered). Said under the sign-in
    /// screen, those are gone before anyone can see them. The caller says them here instead.
    var whenItOpens: () -> Void = {}

    func body(content: Content) -> some View {
        content
            .allowsHitTesting(account.gateIsOpen)
            .accessibilityHidden(!account.gateIsOpen)
            .overlay {
                if !account.gateIsOpen { AccountGateView() }
            }
            .task { await stampLoop() }
            .onChange(of: scenePhase) { _, _ in stampFlightMarker() }
            .onChange(of: account.gateIsOpen) { _, open in
                if open { whenItOpens() }
            }
    }

    @MainActor private func stampLoop() async {
        while !Task.isCancelled {
            stampFlightMarker()
            try? await Task.sleep(nanoseconds: 15_000_000_000)
        }
    }

    /// The scene-phase call matters most on the way to the background: it is the last word before a
    /// suspension the app may not come back from.
    ///
    /// ⚠️ ONLY A SPEED MEASURED WITH A LIVE FIX IS STAMPED. `accountGateSpeedKt` falls back to the last
    /// speed the receiver ever gave, which is right for "is it moving, as far as anyone knows" and
    /// wrong here: the marker is written with the time NOW, so a cruise speed remembered from
    /// before a three-hour stop in the FBO would be stamped as flying this minute, every fifteen
    /// seconds, for as long as the fixes indoors carry no speed of their own. Nothing is lost by
    /// leaving those out. The stamp made while that speed was live still vouches for its hour.
    @MainActor private func stampFlightMarker() {
        let readout = model.gpsReadout
        let measuredNow = !readout.isLastKnown && !readout.isSpeedOld && readout.groundSpeedKt != nil
        AccountGate.FlightMarker.stamp(speedKt: measuredNow ? model.accountGateSpeedKt : nil,
                                       recording: model.flightRecorder.isRecording)
    }
}

/// The sign-in screen a device that has not registered opens on.
///
/// Three parts: a title, the same `SignInView` that sits behind Settings → Account, and a footer
/// that says where the pilot stands. The footer is the part that makes this safe to put in front of
/// an EFB, and it is driven entirely by `AccountGate.ExitWatch`:
///
/// - **`.exitOffered`**: "Continue without signing in", with one line saying why. Once it is on
///   screen it stays, and tapping it never refuses.
/// - **`.checking`**: nothing is proven yet. This lasts seconds, and it has a bound: twenty of
///   them, or forty-five while iOS has its Location question up.
/// - **`.required`**: the account host answered a moment ago AND a fresh position has sat still,
///   and nothing says the aircraft is in use (moving, moved inside the last hour, or a flight on
///   the books). Only then is there no way past, and it lapses the moment either proof does.
///
/// # Two loops, and why there are two
///
/// The **tick** runs once a second. It hands the watch what the app knows about motion, and if the
/// aircraft is doing thirty knots it takes this screen away without being asked: nobody signs in on
/// the takeoff roll. The **host loop** asks the account server whether it is there whenever the
/// watch wants to know. They are separate because the question to the server can take six seconds
/// to fail, and the motion check must not wait behind it.
///
/// Both stop when this view leaves the screen. Both run on the main actor, because the watch is a
/// value in `@State` and every change to it has to happen there.
struct AccountGateView: View {
    @EnvironmentObject var model: AppModel
    @EnvironmentObject var account: AccountStore
    @Environment(\.scenePhase) private var scenePhase

    @State private var watch = AccountGate.ExitWatch()
    /// The aircraft was moving inside the last hour, as of the moment this screen appeared
    /// (`AccountGate.FlightMarker`). Read once: it is about the launch, and what happens after that
    /// is the live motion's to say.
    ///
    /// This is what covers a relaunch on the taxiway, in the run-up or in a hover, where the aircraft
    /// is in use and yet standing still with a connection, which is exactly what "parked" looks like
    /// to the two proofs. It can only offer the exit.
    @State private var movedRecently = AccountGate.FlightMarker.movedRecently()
    /// The scene went all the way to the background since the watch last started from nothing.
    @State private var wasInBackground = false
    /// A `@StateObject` so that one manager is made for the life of the screen. A plain stored
    /// property, or a `@State` default, would build a new `CLLocationManager` every time the layer
    /// above re-renders, which while GPS is live is several times a second.
    @StateObject private var locationAuthority = LocationAuthority()

    #if DEBUG
    /// `--account-gate-reach` and `--account-gate-motion`, read once. See `AccountGate`.
    private static let forcedReach = AccountGate.debugForcedReach(arguments: CommandLine.arguments)
    private static let forcedMotion = AccountGate.debugForcedMotion(arguments: CommandLine.arguments)
    /// Where a forced `parked` says the aircraft is. Any fixed point will do; this one is Denver.
    private static let forcedParkedCoord = Coord(lat: 39.8617, lon: -104.6731)
    #endif

    var body: some View {
        let p = model.palette
        ZStack {
            // Opaque, edge to edge, and it takes every touch that the form above it does not. The
            // root underneath is already closed to touches by `AccountGateLayer`; this is the second
            // lock on the same door.
            p.bg
                .contentShape(Rectangle())
                .ignoresSafeArea()
            VStack(spacing: 0) {
                header(p)
                SignInView()
                footer(p)
            }
            .frame(maxWidth: 560)
        }
        // `RootTabView` sets these for itself, inside itself. This sits outside it.
        .tint(p.accent)
        .preferredColorScheme(model.theme.colorScheme)
        .task { await tickLoop() }
        .task { await hostLoop() }
        .onChange(of: scenePhase) { _, phase in
            // A wall proven at home on Wi-Fi must not still be standing when the app is brought
            // back at a strip with no signal.
            //
            // Only a real trip to the background counts. The scene also goes inactive and comes back
            // for the Location prompt, the Apple sign-in sheet, a notification banner and Control
            // Centre, and forgetting the proofs for each of those would restart the wait every time
            // one of them crossed the screen. A suspension is also caught by the gap between ticks.
            if phase == .background { wasInBackground = true }
            if phase == .active, wasInBackground {
                wasInBackground = false
                watch.resumed()
            }
        }
    }

    // MARK: Pieces

    /// Only the title. The reason an account is needed is the first thing in `SignInView`, and it
    /// is said once.
    private func header(_ p: Palette) -> some View {
        Text("Sign in to Obelisk")
            .font(.dsDisplayL).foregroundStyle(p.text)
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityAddTraits(.isHeader)
            .accessibilityIdentifier("account-gate-title")
            .frame(maxWidth: .infinity)
            .padding(.horizontal, 16).padding(.top, 18).padding(.bottom, 4)
    }

    /// Pinned under the form, not inside its scroll view: the way out must never be something the
    /// pilot has to scroll to find.
    private func footer(_ p: Palette) -> some View {
        VStack(spacing: 8) {
            footerContent(p)
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 16).padding(.top, 10).padding(.bottom, 12)
        .background(p.bg)
        .overlay(alignment: .top) { Rectangle().fill(p.hairline).frame(height: DS.Stroke.control) }
    }

    @ViewBuilder private func footerContent(_ p: Palette) -> some View {
        switch watch.verdict {
        case .exitOffered(let reason):
            // No `disabled`, no confirmation, no condition. `ExitWatch` never withdraws an offered
            // exit so that this button cannot vanish under a finger, and the store's side of it
            // has no guard either.
            Button {
                account.continueWithoutSigningIn()
            } label: {
                Text("Continue without signing in")
                    .frame(maxWidth: .infinity).padding(.vertical, 6)
            }
            .buttonStyle(.outlined(p))
            .accessibilityIdentifier("account-gate-continue")

            Text(Self.exitLine(reason))
                .font(.dsLabelS).foregroundStyle(p.textDim)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("account-gate-reason")
        case .checking:
            HStack(spacing: 8) {
                ProgressView().controlSize(.small).tint(p.accent)
                Text("Checking the connection and GPS…")
                    .font(.dsLabelS).foregroundStyle(p.textDim)
                    .accessibilityIdentifier("account-gate-checking")
            }
        case .required:
            Text("This device has a connection and is not moving. Sign in or create an account "
                 + "to continue.")
                .font(.dsLabelS).foregroundStyle(p.textDim)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("account-gate-required")
        }
    }

    /// Why the exit is there, and what happens next. The second sentence is the same every time so
    /// that nobody takes "continue" for "never".
    ///
    /// `.moving` covers more than an aircraft moving this second: one that moved inside the last
    /// hour, a recording that was cut off, and an engine-out engagement still on the books. So its
    /// sentence says "in use", which is true of all of them, and does not say "moving".
    ///
    /// `.signInUnanswered` likewise covers both a sign-in the server never answered and three
    /// refusals in a launch, so its sentence does not say the server failed to answer.
    private static func exitLine(_ reason: AccountGate.ExitWatch.ExitReason) -> String {
        let why: String
        switch reason {
        case .moving:
            // Moving now, moved inside the last hour, a recording cut off, or an engine-out
            // engagement still on the books. One sentence that is true of all four.
            why = "The aircraft is in use, so signing in can wait."
        case .noConnection:
            why = "Obelisk cannot reach the account server from here."
        case .cannotConfirmParked:
            why = "Obelisk cannot confirm that the aircraft is parked."
        case .signInUnanswered:
            // No answer from the server, or three refusals in one launch. See
            // `AccountStore.noteIfUnanswered`.
            why = "Signing in did not go through."
        }
        return why + " Obelisk will ask again the next time it opens."
    }

    // MARK: The tick

    @MainActor private func tickLoop() async {
        while !Task.isCancelled {
            tickOnce()
            try? await Task.sleep(nanoseconds: 1_000_000_000)
        }
    }

    /// One second of the watch. The first runs as the screen appears, so an aircraft that is
    /// already moving is offered the exit with the first frame and not a second later.
    @MainActor private func tickOnce() {
        // Stepped on a copy and written back once: one change to `@State` a second, and nothing
        // here reads the property back after writing it.
        var next = watch
        next.tick(currentTick(now: Date()))
        if account.signInWentUnanswered { next.signInWentUnanswered() }
        watch = next

        // Fast enough that nobody is parked. The screen takes itself away.
        //
        // ⚠️ THE REAL SPEED ONLY. `accountGateSpeedKt` is nil while the desk tools are faking a
        // position, and a forced `--account-gate-motion` never reaches it, so no test and no demo
        // flight can dismiss the account screen this way.
        #if DEBUG
        // Nor may a location the simulator was left with (`simctl location start`) take the screen
        // away from a UI test that pinned the motion: a pinned motion is the only motion there is.
        if Self.forcedMotion != nil { return }
        #endif
        if let kt = model.accountGateSpeedKt, kt.isFinite, kt >= AccountGate.FlightMarker.flyingKt {
            account.continueWithoutSigningIn()
        }
    }

    /// What the app knows this second, as the watch wants it.
    @MainActor private func currentTick(now: Date) -> AccountGate.ExitWatch.Tick {
        #if DEBUG
        // A forced motion replaces everything the watch is told about motion, the Location question
        // included, so a UI test meets the same screen on a simulator that has never been asked.
        if let forced = Self.forcedMotion {
            var tick = AccountGate.ExitWatch.Tick(now: now)
            switch forced {
            case .parked:
                // What `ParkedWatch` wants to see: heard just now, standing still, satellite-grade.
                tick.fix = AccountGate.MotionSample(coord: Self.forcedParkedCoord, heardAt: now,
                                                    speedKt: 0, accuracyM: 5)
            case .moving:
                tick.moving = true
            case .unknown:
                break
            }
            return tick
        }
        #endif
        return AccountGate.ExitWatch.Tick(now: now,
                                          moving: model.isRealAircraftMoving,
                                          flightInProgress: model.accountGateFlightInProgress || movedRecently,
                                          locationUndecided: locationAuthority.isUndecided,
                                          fix: model.accountGateFix)
    }

    // MARK: The host

    @MainActor private func hostLoop() async {
        while !Task.isCancelled {
            if watch.needsHostAsk {
                watch.hostAsked()
                let answered = await probe()
                if Task.isCancelled { return }
                // The watch ignores this if the scene came back in the meantime: an answer from
                // before a suspension is about a moment that no longer counts.
                watch.hostAnswered(answered)
            }
            try? await Task.sleep(nanoseconds: 500_000_000)
        }
    }

    /// Ask the account host whether it is there. A real request, because nothing short of one can
    /// tell working internet from a cockpit Wi-Fi with nothing behind it.
    @MainActor private func probe() async -> Bool {
        #if DEBUG
        if let forced = Self.forcedReach {
            switch forced {
            case .yes:
                return true
            case .no:
                return false
            case .hang:
                // Never answers. Ends only when the screen does.
                while !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: 1_000_000_000)
                }
                return false
            }
        }
        #endif
        return await AccountAPI.shared.hostAnswers()
    }
}

/// Whether iOS has been told yet if this app may use Location.
///
/// The watch's window waits while that question is on screen: a pilot reading the prompt has not
/// failed to prove anything. `DeviceLocation` owns the app's real manager and keeps it private, so
/// this holds one of its own. It asks for nothing and starts nothing; it is only read.
private final class LocationAuthority: ObservableObject {
    private let manager = CLLocationManager()

    var isUndecided: Bool { manager.authorizationStatus == .notDetermined }
}

// MARK: - What the gate reads from the app

/// The three things the account screen asks `AppModel`, kept here so the gate's reading of GPS is in
/// one place and `AppModel` itself does not grow.
///
/// None of these changes what "moving" means anywhere else. `isAircraftMoving` keeps its polarity
/// (unknown reads as stopped), which the desk tools and their tests depend on. The gate needs the
/// opposite polarity (unknown must never read as parked), and gets it from `AccountGate.ParkedWatch`
/// being fed the sample below.
extension AppModel {

    /// The speed for the flight marker and for "thirty knots takes the screen away".
    ///
    /// nil while the desk tools are faking a position: a simulated approach must not mark this
    /// device as having flown. Otherwise the readout's speed, or the last one the receiver gave
    /// before the app left the screen.
    var accountGateSpeedKt: Double? {
        if deviceLocation.isSimulating { return nil }
        return gpsReadout.groundSpeedKt ?? deviceLocation.lastKnownSpeedKt
    }

    /// A flight is on the books even though nothing is moving this second: a recording that was
    /// cut off and is waiting to be resumed, or an engine-out engagement. Both survive a restart,
    /// which is the point. A recording that is running is already "moving" in `isAircraftMoving`.
    var accountGateFlightInProgress: Bool {
        flightRecorder.state == .recovered || nrstEngagement != nil
    }

    /// The current position as evidence about being parked, or nil when there is none worth having.
    ///
    /// nil while simulating, when the readout is only the last known one, and when nothing has been
    /// heard. Each of those is "unknown", and the watch counts unknown as not parked.
    ///
    /// - `heardAt` is when the receiver last said anything. A parked receiver repeats itself every
    ///   second and `DeviceLocation` does not publish the repeats, so the published fix's own time
    ///   stands still while the aircraft does; `heardAt` is what keeps moving.
    /// - `speedKt` is the speed measured with this fix, or nil. `GPSKnownNumbers.filling` puts a
    ///   remembered speed into the readout when a fix arrives without one and marks it with
    ///   `isSpeedOld`; a remembered speed says nothing about now, so it is dropped here.
    /// - A device position is doubted when the integrity monitor calls it unreliable or worse, or
    ///   when iOS is blurring it on purpose (Precise Location off). A Stratux fix is not judged by
    ///   that monitor and carries no accuracy.
    var accountGateFix: AccountGate.MotionSample? {
        if deviceLocation.isSimulating { return nil }
        let readout = gpsReadout
        guard !readout.isLastKnown, let coord = readout.coord else { return nil }
        let fromDevice = readout.source == .device
        let heard = fromDevice ? (deviceLocation.heardAt ?? readout.at) : readout.at
        guard let heardAt = heard else { return nil }
        let doubted = fromDevice && (gpsIntegrity.state >= .unreliable || !deviceLocation.isPrecise)
        return AccountGate.MotionSample(coord: coord,
                                        heardAt: heardAt,
                                        speedKt: readout.isSpeedOld ? nil : readout.groundSpeedKt,
                                        accuracyM: readout.horizontalAccuracyM,
                                        isDoubted: doubted)
    }
}
