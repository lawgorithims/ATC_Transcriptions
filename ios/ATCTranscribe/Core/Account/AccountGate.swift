import Foundation

/// The account requirement, as pure functions over values that are handed in.
///
/// From this build an Obelisk account is required. This file is the whole policy, kept free of
/// SwiftUI, the Keychain, the network and the clock so that every case that matters can be tested
/// in a build that has none of them: a Keychain that refuses, a restored iPad, a relaunch at
/// altitude before GPS answers, a cockpit Wi-Fi with no internet behind it.
///
/// # The rules, and what each one is there to prevent
///
/// 1. **The launch gate reads only the registration latch** (`RegistrationLatch`), never the
///    session. A 401, an aged-out session, a dead server or a password changed on the website can
///    end a session. None of them can put a wall in front of a pilot whose device has registered.
/// 2. **Unknown is never negative.** The gate closes only when both stores positively said "not
///    registered". A Keychain that would not look, or a value this code never wrote, opens it.
///    That polarity is the opposite of `Entitlements` and of `InstallIdentity.paywallFirstBuild`,
///    and deliberately: there, a missing record must not read as paid; here, a missing answer must
///    not read as a stranger.
/// 3. **Decided once, and it only ever opens.** `AccountStore` evaluates the gate in `init` and
///    after that may only open it. Nothing that happens in a running session (a refresh, a
///    sign-out, a foreground, Split View) can raise a wall over a map somebody is flying with.
/// 4. **A closed gate can always be passed when it cannot fairly be met.** The sign-in screen
///    withholds "Continue without signing in" only while the app holds BOTH proofs at once: the
///    account host answered a real request within about the last minute (a re-ask can stretch
///    that to about a minute and a half), and a fresh, undoubted position has sat still. And only
///    when nothing says the aircraft is in use: it is not moving, it has not moved in the last
///    hour, and no flight is on the books. Anything unknown counts as flying or as no connection.
///    Three refused sign-ins in one launch offer the exit as well (`AccountStore`). See
///    `ExitWatch`.
/// 5. **Nothing time-derived closes anything.** The clock appears only in terms that open.
///
/// What this cannot do is be airtight against a pilot who does not want an account: airplane
/// mode, Location switched off, or an iPad whose position carries too little to prove it is parked
/// all lead to the exit. That softness is the price of rule 4, and rule 4 is the reason the app may
/// be opened in flight at all.
enum AccountGate {

    // MARK: - The launch decision

    /// Whether the sign-in screen is up when the app opens.
    ///
    /// | defaults \ keychain | registered | released | absent | unknown |
    /// |---|---|---|---|---|
    /// | registered | open | open | open | open |
    /// | released | open | CLOSED | CLOSED | open |
    /// | absent | open | CLOSED | CLOSED | open |
    /// | unknown | open | open | open | open |
    ///
    /// An unsigned build's Keychain answers -34018 to everything, so such a build never closes the
    /// gate by itself. A debug launch argument closes it for the tests that need to meet it.
    static func isClosedAtLaunch(_ reading: RegistrationLatch.Reading) -> Bool {
        if reading.isRegistered { return false }
        if reading.defaults == .unknown || reading.keychain == .unknown { return false }
        return true
    }

    /// Whether to write `registered` at launch: the back-fill for devices that signed in before the
    /// latch existed, and the heal for a store that lost its copy.
    ///
    /// - A store already says `registered`: write the other one too (a restored iPad carries the
    ///   UserDefaults copy and not the Keychain one).
    /// - A session token is on the device: registered, whatever else is recorded. A live credential
    ///   outranks a sign-out marker, so a sign-out that died half-way cannot leave a signed-in
    ///   pilot behind a wall.
    /// - The device has signed in before (`AccountStore.hasEverSignedIn`) and no sign-out is on
    ///   record: registered. On a device from 1.0 or 1.0.1 a pilot who signed out cannot be told
    ///   from one whose session the server ended, so both take the safe direction.
    ///
    /// It never writes a negative, and it runs at every launch: once a store holds `released`, the
    /// last clause stops applying until the pilot signs in again.
    static func shouldRegisterAtLaunch(_ reading: RegistrationLatch.Reading,
                                       hasEverSignedIn: Bool,
                                       tokenFound: Bool) -> Bool {
        if reading.isRegistered { return true }
        if tokenFound { return true }
        return hasEverSignedIn && !reading.isReleased
    }

    // MARK: - What the app remembers about flying, across a restart

    /// When the aircraft was last seen moving, kept in UserDefaults so it outlives the process.
    ///
    /// `DeviceLocation.lastKnownSpeedKt` remembers a speed across a background, not across a
    /// jettison, and iOS jettisoning the backgrounded app in the air is routine. Without this a
    /// relaunch at altitude reads "not moving" until the first new fix, which is the instant the
    /// gate is decided.
    ///
    /// It can only open. A stamp counts for an hour either side of the clock, so a clock that was
    /// changed makes it stop vouching, or vouch for up to two hours in all.
    enum FlightMarker {
        static let movingKey = "atc.account.lastMovingAt"
        static let flyingKey = "atc.account.lastFlyingAt"
        /// `AppModel.isAircraftMoving`'s line: enough to offer the exit at the first frame.
        static let movingKt = 5.0
        /// Fast enough that nobody is parked: enough to not show the sign-in screen at all.
        static let flyingKt = 30.0
        static let vouchesForS: TimeInterval = 3600

        /// Note the speed as of now. `recording` counts as moving at any speed, as it does in
        /// `AppModel.isAircraftMoving`.
        static func stamp(speedKt: Double?, recording: Bool,
                          defaults: UserDefaults = .standard, now: Date = Date()) {
            let kt = speedKt ?? 0
            guard kt.isFinite else { return }
            if recording || kt >= movingKt {
                defaults.set(now.timeIntervalSince1970, forKey: movingKey)
            }
            if kt >= flyingKt {
                defaults.set(now.timeIntervalSince1970, forKey: flyingKey)
            }
        }

        static func movedRecently(defaults: UserDefaults = .standard, now: Date = Date()) -> Bool {
            vouches(defaults.object(forKey: movingKey), now: now)
        }

        static func flewRecently(defaults: UserDefaults = .standard, now: Date = Date()) -> Bool {
            vouches(defaults.object(forKey: flyingKey), now: now)
        }

        private static func vouches(_ value: Any?, now: Date) -> Bool {
            guard let at = value as? Double, at.isFinite else { return false }
            return abs(now.timeIntervalSince1970 - at) < vouchesForS
        }

        static func resetForTests(defaults: UserDefaults = .standard) {
            defaults.removeObject(forKey: movingKey)
            defaults.removeObject(forKey: flyingKey)
        }
    }

    // MARK: - While the gate is closed: may the pilot continue without signing in?

    /// One position, as far as the gate is concerned.
    struct MotionSample: Equatable {
        var coord: Coord
        /// When the receiver last said anything, not when this was sampled. One old fix read eight
        /// times must not prove eight seconds of standing still.
        var heardAt: Date
        /// Measured WITH this fix. nil for a remembered speed or none.
        var speedKt: Double?
        /// nil from a Stratux, whose fix counts as good.
        var accuracyM: Double?
        /// The integrity monitor does not trust this position, or iOS is blurring it on purpose.
        var isDoubted = false

        /// Whether this fix may count toward "parked".
        ///
        /// ⚠️ A FIX WITHOUT A SPEED DOES NOT MEAN PARKED (`Core/GPSMotion.swift` says so in capitals,
        /// and why). A receiver on its way down, and an iPad that only has the cockpit Wi-Fi to go
        /// on, both send coarse fixes with no speed, and Apple may have mapped that Wi-Fi to the
        /// home hangar. So a fix with no speed counts only when it is satellite-grade (30 m or
        /// better), and `ParkedWatch` then needs several of them, fresh, in one place.
        func countsTowardParked(_ config: ExitWatch.Config) -> Bool {
            if isDoubted { return false }
            if let kt = speedKt {
                guard kt.isFinite, kt >= 0, kt < config.parkedKt else { return false }
                // No accuracy is a Stratux fix and counts as good. A negative one is CoreLocation
                // saying the position is invalid, and that is not a small number.
                guard let accuracy = accuracyM else { return true }
                return accuracy >= 0 && accuracy <= config.maxAccuracyM
            }
            guard let accuracy = accuracyM else { return false }
            return accuracy >= 0 && accuracy <= config.maxSpeedlessAccuracyM
        }
    }

    /// Proof that the aircraft is standing still: several fresh fixes, in one place, over a dwell.
    struct ParkedWatch: Equatable {
        private var anchor: Coord?
        private var anchorHeardAt: Date?
        private var lastHeardAt: Date?
        private var fixes = 0

        /// Take one sample and say whether "parked" is proven as of `now`.
        ///
        /// Any sample that does not count, and any silence longer than `freshS`, starts the proof
        /// again from nothing. A proof is held only while fixes keep arriving, so a receiver that
        /// went quiet on the ramp cannot vouch for an aircraft that has since taken off.
        mutating func note(_ sample: MotionSample?, now: Date, config: ExitWatch.Config) -> Bool {
            guard let sample, sample.countsTowardParked(config),
                  abs(now.timeIntervalSince(sample.heardAt)) <= config.freshS else {
                self = ParkedWatch()
                return false
            }
            if let from = anchor, let since = anchorHeardAt, let last = lastHeardAt,
               sample.heardAt >= last,
               Geo.nmBetween(from, sample.coord) * 1852 <= config.stillRadiusM {
                if sample.heardAt > last {
                    fixes += 1
                    lastHeardAt = sample.heardAt
                }
                return fixes >= config.parkedFixes
                    && sample.heardAt.timeIntervalSince(since) >= config.parkedDwellS
            }
            anchor = sample.coord
            anchorHeardAt = sample.heardAt
            lastHeardAt = sample.heardAt
            fixes = 1
            return false
        }
    }

    /// Whether the sign-in screen offers "Continue without signing in", as a reducer the view
    /// steps once a second.
    ///
    /// # The three verdicts
    ///
    /// - `.checking`: nothing is proven either way yet. No exit, for a bounded time only.
    /// - `.required`: both proofs are in hand right now. No exit. This is the only firm wall, and
    ///   it lapses back to `.checking` the moment either proof does.
    /// - `.exitOffered`: the exit is on screen, and it stays there. An offered exit is never
    ///   withdrawn, so a button cannot vanish under a finger, and tapping it never refuses.
    ///
    /// # What offers the exit
    ///
    /// At once: the aircraft is moving, or moved inside the last hour as of the moment the screen
    /// appeared (`FlightMarker.movedRecently`, which the view folds into `Tick.flightInProgress`);
    /// a recording that was cut off or an engine-out engagement is on the books; the account host
    /// did not answer; or signing in did not go through (an attempt ended without the server's own
    /// answer, or the pilot was refused `AccountStore.refusalsThatOfferTheExit` times in this
    /// launch). These are looked at before the proofs are, so they offer the exit even with both
    /// proofs in hand.
    /// After `windowTicks` seconds: the two proofs have not both arrived. After `watchdogTicks`
    /// seconds of `.checking` since the proofs were last thrown away, because the window waits
    /// while iOS has its Location question on screen and a wait must still end.
    ///
    /// # Nothing proven survives a suspension
    ///
    /// A wall proven at home on Wi-Fi must not still be standing when the app is brought back at a
    /// strip with no signal. A gap between ticks, or the scene coming back, throws both proofs away
    /// and starts again from `.checking`.
    struct ExitWatch: Equatable {

        struct Config: Equatable {
            /// Seconds in a row without both proofs before the exit is offered.
            ///
            /// Twenty, not twelve. The parked proof needs fixes eight seconds apart, so a window of
            /// twelve left four seconds for the first countable fix to arrive, and a receiver that
            /// took longer handed over the exit for good. The cost of the longer window is paid only
            /// by a device that has never registered, has a working connection, and has nothing at
            /// all saying it is moving: every sign of flight still offers the exit at once.
            var windowTicks = 20
            /// The longest one unbroken spell of `.checking` may last, even while the window is waiting
            /// on a Location prompt. A return from the background starts the count again.
            var watchdogTicks = 45
            /// A host answer older than this is asked for again. The answer already held stands
            /// while that re-ask is out, so in practice it can vouch for a little longer: sixty
            /// seconds, the host loop's half-second poll, and then the probe's own time to fail
            /// (six seconds idle, capped by the session at thirty). About ninety seconds at most.
            var hostValidTicks = 60
            var parkedDwellS: TimeInterval = 8
            var parkedFixes = 3
            /// A fix heard longer ago than this proves nothing about now.
            var freshS: TimeInterval = 10
            var parkedKt = 5.0
            var stillRadiusM = 100.0
            var maxAccuracyM = 100.0
            /// A fix with no speed counts only at this accuracy or better. See `MotionSample`.
            var maxSpeedlessAccuracyM = 30.0
            /// Ticks further apart than this mean the process was not running in between.
            var suspendedGapS: TimeInterval = 5
        }

        enum ExitReason: Equatable {
            case moving
            case noConnection
            case cannotConfirmParked
            case signInUnanswered
        }

        enum Verdict: Equatable {
            case checking
            case required
            case exitOffered(ExitReason)
        }

        enum Host: Equatable {
            case unasked
            case asking
            case answered
        }

        /// What the view saw this second.
        struct Tick: Equatable {
            var now: Date
            /// Recording, or five knots or more as far as anyone knows, and not an airplane the
            /// desk tools are faking (`AppModel.isRealAircraftMoving`).
            var moving = false
            /// A recording that was cut off, or an engine-out engagement, is still on the books.
            /// The view also sets this when the aircraft moved inside the last hour
            /// (`FlightMarker.movedRecently`, read once as the screen appears).
            var flightInProgress = false
            /// iOS has not been told yet whether this app may use Location.
            var locationUndecided = false
            var fix: MotionSample?
        }

        let config: Config
        private(set) var verdict: Verdict = .checking
        private(set) var host: Host = .unasked
        /// The host has answered and nothing has contradicted it since. Stands while a re-ask is out.
        private var hostHeld = false
        private var hostAgeTicks = 0
        private var checkingTicks = 0
        private var unprovenTicks = 0
        private var lastTickAt: Date?
        private var parked = ParkedWatch()

        init(config: Config = Config()) {
            self.config = config
        }

        var exitOffered: Bool {
            if case .exitOffered = verdict { return true }
            return false
        }

        /// The view should ask the account host now.
        var needsHostAsk: Bool { !exitOffered && host == .unasked }

        // MARK: Events

        mutating func hostAsked() {
            if host == .unasked { host = .asking }
        }

        /// The host probe came back. An answer that arrives after the proofs were thrown away is
        /// about a moment that no longer counts, and is ignored.
        mutating func hostAnswered(_ answered: Bool) {
            guard host == .asking else { return }
            if answered {
                host = .answered
                hostHeld = true
                hostAgeTicks = 0
            } else {
                host = .unasked
                hostHeld = false
                offer(.noConnection)
            }
        }

        /// Signing in did not go through (`AccountStore.signInWentUnanswered`): an attempt ended
        /// without the server's own answer (no connection, a server error, a page that was not
        /// ours), or the pilot was refused three times in this launch. The pilot tried and could
        /// not, so the exit is theirs.
        mutating func signInWentUnanswered() {
            offer(.signInUnanswered)
        }

        /// The scene came back to the foreground.
        mutating func resumed() {
            forgetProofs()
        }

        mutating func tick(_ tick: Tick) {
            defer { lastTickAt = tick.now }
            if exitOffered { return }
            if tick.moving || tick.flightInProgress {
                offer(.moving)
                return
            }
            if let last = lastTickAt {
                let gap = tick.now.timeIntervalSince(last)
                if gap > config.suspendedGapS || gap < 0 { forgetProofs() }
            }
            if host == .answered {
                hostAgeTicks += 1
                // Ask again. The proof already held stands while that is out, and a failed re-ask
                // offers the exit.
                if hostAgeTicks >= config.hostValidTicks { host = .unasked }
            }
            let isParked = parked.note(tick.fix, now: tick.now, config: config)
            if hostHeld && isParked {
                verdict = .required
                checkingTicks = 0
                unprovenTicks = 0
                return
            }
            verdict = .checking
            checkingTicks += 1
            if !tick.locationUndecided { unprovenTicks += 1 }
            if unprovenTicks >= config.windowTicks || checkingTicks >= config.watchdogTicks {
                offer(hostHeld ? .cannotConfirmParked : .noConnection)
            }
        }

        private mutating func forgetProofs() {
            host = .unasked
            hostHeld = false
            hostAgeTicks = 0
            parked = ParkedWatch()
            checkingTicks = 0
            unprovenTicks = 0
            if !exitOffered { verdict = .checking }
        }

        private mutating func offer(_ reason: ExitReason) {
            if !exitOffered { verdict = .exitOffered(reason) }
        }
    }

    // MARK: - Which sign-in failures hand the pilot the exit

    /// Whether a failed sign-in attempt ended without the server's own answer.
    ///
    /// A wrong password, an address already in use, "that option isn't available, try email": the
    /// server (or Apple) answered, the way in is still open, and the wall stands. No connection, a
    /// 5xx, a page that was not ours, a reply we could not read: the pilot tried and the service
    /// did not meet them, so they may continue without it.
    ///
    /// One refusal keeps the wall standing. Refusals that keep coming do not: `AccountStore`
    /// counts them and offers the exit at the third in a launch, whatever this says about each.
    static func leavesSignInUnanswered(_ error: AccountError) -> Bool {
        switch error {
        case .offline, .badResponse, .unauthorized:
            return true
        case .message, .cancelled:
            return false
        }
    }

    // MARK: - Debug launch arguments

    #if DEBUG
    /// What a proof is pinned to, for the UI tests that need to meet each state of the screen.
    enum ForcedReach: Equatable { case yes, no, hang }
    enum ForcedMotion: Equatable { case parked, moving, unknown }

    /// `--account-gate open|closed`. true closes the gate, false opens it, nil decides from the latch.
    ///
    /// ⚠️ `#if DEBUG` ONLY, like `--entitlement`: in a release build this would let anyone who can
    /// set a launch argument decide whether the app asks for an account.
    ///
    /// Parsed from the argument list, never through UserDefaults. `DownloadPolicy` records why: a
    /// `-key value` launch argument lands in UserDefaults' ARGUMENT domain, which outranks every
    /// other domain and is read-only.
    ///
    /// Two launches are opened without being asked, so that nothing that exists today has to change:
    /// a UI-test launch (every file but `EFBOnlyChromeUITests` passes `-atc.onboardingDismissed`, and
    /// the token itself is looked for on the command line), and the app hosting the unit tests.
    static func debugClosedOverride(arguments: [String], environment: [String: String]) -> Bool? {
        if let i = arguments.firstIndex(of: "--account-gate"), i + 1 < arguments.count {
            switch arguments[i + 1].lowercased() {
            case "closed": return true
            case "open":   return false
            default:
                assertionFailure("--account-gate: unknown value '\(arguments[i + 1])'")
                return nil
            }
        }
        if arguments.contains("-atc.onboardingDismissed") { return false }
        if environment["XCTestConfigurationFilePath"] != nil { return false }
        return nil
    }

    /// `--account-gate-reach yes|no|hang`: pin what the host probe says. `hang` never answers.
    static func debugForcedReach(arguments: [String]) -> ForcedReach? {
        guard let i = arguments.firstIndex(of: "--account-gate-reach"), i + 1 < arguments.count else {
            return nil
        }
        switch arguments[i + 1].lowercased() {
        case "yes":  return .yes
        case "no":   return .no
        case "hang": return .hang
        default:
            assertionFailure("--account-gate-reach: unknown value '\(arguments[i + 1])'")
            return nil
        }
    }

    /// `--account-gate-motion parked|moving|unknown`: pin what the motion evidence says.
    static func debugForcedMotion(arguments: [String]) -> ForcedMotion? {
        guard let i = arguments.firstIndex(of: "--account-gate-motion"), i + 1 < arguments.count else {
            return nil
        }
        switch arguments[i + 1].lowercased() {
        case "parked":  return .parked
        case "moving":  return .moving
        case "unknown": return .unknown
        default:
            assertionFailure("--account-gate-motion: unknown value '\(arguments[i + 1])'")
            return nil
        }
    }
    #endif
}
