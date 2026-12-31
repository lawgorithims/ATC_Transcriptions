import Combine
import Foundation

/// The pilot's account, as the app holds it.
///
/// # An account is REQUIRED, and what requires it is not the session
///
/// From this build Obelisk asks for an account before it opens, for one reason: the pilot's plan
/// lives on it. Nothing is sold in this build and every feature stays unlocked (the next section
/// says why the two are kept apart).
///
/// An EFB that wants a login before it will show a sectional is useless on a ramp with no signal,
/// and worse than useless in the air. So the requirement is built to give way, and it starts with
/// this store holding TWO values where it used to hold one:
///
/// - The **session**: `state`, and the token in the Keychain. It is the server's to end. Thirty
///   unused days, a 401, or a password changed on the website ends it. When it ends, Settings says
///   "sign in again" and nothing else changes.
/// - The **registration**: `RegistrationLatch`. Local, written when a sign-in succeeds, and cleared
///   only by the pilot's own Sign out or Delete account. Nothing the network says can clear it.
///
/// The launch gate (`gateIsOpen`) reads the registration and NEVER the session. Tie it to the
/// session and every way a session can end, including one bad deploy that answers 401 to
/// everybody, puts a sign-in wall in front of a pilot at the next airport.
///
/// The gate is decided once, at the end of `init`, and after that it may only open. So:
///
/// - a device that has registered never meets the sign-in screen again because of anything the
///   server said;
/// - nothing that happens in a running session (a refresh, a 401, a sign-out, a foreground) can
///   raise a wall over a map somebody is flying with. The pilot's own sign-out brings the screen
///   back at the NEXT launch;
/// - the sign-in screen is not shown at all within an hour of the aircraft doing thirty knots, and
///   when it is shown it can be passed with "Continue without signing in" unless the app can prove
///   both that the account host is answering and that the aircraft is parked, and has not seen
///   the aircraft moving in the last hour. Three refused sign-ins in one launch offer that way
///   past as well (`noteIfUnanswered`).
///
/// The rules, and what each one is there to prevent, are in `AccountGate`.
///
/// # Why this is NOT wired into `EntitlementStore`
///
/// It would be one line, and it would be wrong today. `EntitlementStore.resolve()` deliberately
/// grants everything in this build (M1) so the capability gate's plumbing can be proven under real
/// use before money is involved, and the StoreKit rail that is supposed to be the primary signal
/// does not exist yet. Joining them now would mean a pilot's charts could go dark because a Stripe
/// webhook was slow — exactly the failure the fail-open rule exists to prevent.
///
/// So this store reports what the **web/Stripe rail** says, for the account screen to display, and
/// `EntitlementStore` stays the only thing that gates a capability. When M3 lands,
/// `EntitlementStore.resolve()` takes the *higher* of StoreKit and this, and this comment goes away.
///
/// **One condition on that change, and it is a safety one.** This store's tier must enter that
/// gate (the capability gate, not the launch gate above, which it never enters at all) as an
/// `EntitlementCurrency`, never as a `Bool` or a bare `Tier`. A refresh that cannot reach the
/// server has to land as `.unverified(lastVerified:)`, which grants exactly what `.verified`
/// grants; only an expiry we can see has passed may become `.lapsed`. Wire it as a boolean and
/// every reason this file fails open is undone one layer up — the pilot keeps a session and loses
/// the charts anyway.
///
/// # Fail open
///
/// Only a definite `401` from the server clears the credential. A timeout, a captive portal or a
/// dead cell site leaves the pilot signed in with the last known snapshot, because the alternative
/// is signing someone out of their own app mid-flight. Same rule as `EntitlementCurrency`.
///
/// # And even a definite 401 waits for the aircraft to stop
///
/// Once a pilot is signed in they stay signed in, as near to permanently as the design allows: the
/// session is a 30-day sliding one (the server pushes expiry back to a full 30 days on any use
/// inside the last 15), the credential lives in the Keychain, and an *involuntary* sign-out is
/// held until the wheels stop — see `discardCredentialWhenStopped()`.
///
/// The reason is that the refresh carrying that 401 is one nobody requested: it fires at launch and
/// on every `scenePhase == .active`, so an app backgrounded at altitude and reopened is the exact
/// trigger. Today a sign-out costs no capability, so this is mostly a matter of not startling
/// somebody who is flying an airplane. At M3 it stops being cosmetic, which is the other half of
/// the condition stated above.
///
/// The pilot's own Sign out and Delete account wait for the wheels to stop too, though they are
/// refused rather than held (`waitUntilStopped`). They used to be immediate, because the pilot
/// asked. Now each one re-arms the launch gate, and the next launch can be in the air: iOS
/// jettisoning the backgrounded app at altitude is routine. Nobody needs to sign out in flight.
///
/// "Moving" here is `AppModel.isRealAircraftMoving`, where the last speed the receiver gave stands
/// until a newer one replaces it. So an aircraft that was moving when GPS went quiet reads as
/// moving until a slower fix arrives or the app is started again, and the account page says so
/// next to the refusal ("If the aircraft is parked, close and reopen Obelisk.").
@MainActor
final class AccountStore: ObservableObject {

    enum State: Equatable {
        case signedOut
        case signedIn(AccountSnapshot)

        var snapshot: AccountSnapshot? {
            if case .signedIn(let snapshot) = self { return snapshot }
            return nil
        }
    }

    @Published private(set) var state: State = .signedOut

    /// A call is in flight. Drives the sign-in button's spinner and disables the form.
    @Published private(set) var isWorking = false

    /// The last thing that went wrong, ready to show. Settable so a view can clear it when the
    /// pilot edits a field — a stale "incorrect password" under a corrected one is its own bug.
    @Published var errorMessage: String?

    var isSignedIn: Bool { state.snapshot != nil }
    var user: AccountUser? { state.snapshot?.user }
    var entitlement: AccountEntitlement? { state.snapshot?.entitlement }

    // MARK: The account requirement

    /// Whether the app is open to the pilot. `false` puts the sign-in screen in front of it.
    ///
    /// ⚠️ ASSIGNED `false` IN ONE PLACE ONLY: THE END OF `init`. EVERY OTHER ASSIGNMENT IN THIS FILE
    /// SETS IT `true`, AND IT HAS TO STAY THAT WAY.
    ///
    /// That is rule 3 in `AccountGate`: decided once, and it only ever opens. A second place that
    /// could close it is a wall that can drop onto a running session, over a map somebody is flying
    /// with. Not a refresh, not a 401, not a sign-out and not a foreground may do that. The pilot's
    /// own sign-out writes the latch, and the NEXT launch reads it.
    @Published private(set) var gateIsOpen = true

    /// Whether this device has registered an account, as far as this launch knows.
    ///
    /// For display only: the Settings row and the sign-in notice use it to tell "signed out, sign in
    /// again" from "new here". Nothing is decided from it. It stays true through a 401, because a
    /// session ending is not the device un-registering.
    @Published private(set) var isDeviceRegistered = false

    /// Signing in did not go through in this launch: an attempt ended without the server's own
    /// answer (no connection, a server error, a page that was not ours;
    /// `AccountGate.leavesSignInUnanswered`), or the pilot was refused `refusalsThatOfferTheExit`
    /// times.
    ///
    /// The sign-in screen offers "Continue without signing in" once this is set. It is never reset
    /// in a launch: the pilot tried and the service did not meet them, and a later attempt failing
    /// differently does not take that back.
    @Published private(set) var signInWentUnanswered = false

    /// The sign-in screen was up when this launch began. Set once, in `init`, and never cleared.
    ///
    /// For the two things that used to come up by themselves at launch, What's New and the chart
    /// offer. They wait for the sign-in screen, and that screen can take itself away at thirty
    /// knots, so without this they would land on the map during the takeoff roll. With it they can
    /// tell "the app has just become visible because the aircraft is moving" from an ordinary
    /// launch, and wait for a stop. Not published: nothing redraws because of it.
    private(set) var askedAtLaunch = false

    /// Refusals the pilot has had back from a sign-in in this launch. See `noteIfUnanswered`.
    private var signInRefusals = 0
    /// This many refusals in one launch, and the pilot is offered the way past.
    static let refusalsThatOfferTheExit = 3

    /// What Sign out and Delete account say when they are refused. See `signOut()`.
    static let waitUntilStopped = "Sign out and Delete account are not available while the aircraft is moving."

    /// What the device already shows about an account, for the back-fill in `init`.
    ///
    /// A value handed in, so a test can give its own evidence to its own latch and never read this
    /// device's stores.
    struct RegistrationEvidence: Equatable {
        /// `hasEverSignedIn`: a sign-in has succeeded on this device at some point.
        var hasEverSignedIn: Bool
        /// A session token is in the Keychain. Only a positive `.found` counts.
        var tokenFound: Bool
    }

    // MARK: An involuntary sign-out waits for the wheels to stop

    /// Whether the aircraft is moving. `nil` — nobody wired it up — reads as "not moving".
    ///
    /// Set once at launch in `ATCTranscribeApp`, the provider pattern already used for
    /// `battery.snapshotProvider` and `flightRecorder.fixProvider`. It exists so this store can ask
    /// the question without holding `AppModel`, which ARCHITECTURE §5 names the god-object and
    /// which publishes several times a second during a live session.
    var isMovingProvider: (() -> Bool)?

    /// The server has definitely repudiated this credential, and the aircraft was moving when it
    /// said so. The pilot stays signed in until the next refresh on the ground.
    ///
    /// Published because the account screen says so out loud: a pilot who will be signed out after
    /// landing should learn it from the app, not from a surprise at the next preflight.
    @Published private(set) var sessionEndedPendingLanding = false

    // MARK: Storage

    /// A credential and a cached account record, in the Keychain — never UserDefaults.
    ///
    /// `KeychainBox`'s own note covers why, and it anticipated this exact caller: *"a client secret
    /// is a bearer credential: UserDefaults is plaintext inside the container and goes into
    /// backups."* The cached snapshot rides along in the same store rather than in UserDefaults for
    /// the second reason named there — `...ThisDeviceOnly` stops a backup restore from carrying a
    /// paid-looking record onto a second iPad.
    private let keychain = KeychainBox(service: "com.flycommsight.atctranscribe.account")
    private static let tokenAccount = "session-token"
    private static let snapshotAccount = "account-snapshot"

    private let api: AccountAPI
    /// The one call a sign-out can overtake. Injectable so a test can hold it open without a network.
    private let fetchAccount: (String) async throws -> AccountSnapshot
    /// The registration. Deliberately NOT one of the accounts `clearLocalCredential()` removes: a
    /// 401 ends the session and must leave this alone. Injectable so a test's latch is its own.
    private let latch: RegistrationLatch

    private var token: String? { keychain.string(Self.tokenAccount) }

    /// - Parameters:
    ///   - latch: nil is the latch on this device. A test hands in one built on a private
    ///     UserDefaults suite and a fake Keychain, and then meets the real launch decision: the
    ///     debug override below applies only when no latch was handed in.
    ///   - evidence: nil reads what this device shows (see `RegistrationEvidence`).
    ///   - flewRecently: nil reads `AccountGate.FlightMarker`.
    init(api: AccountAPI = .shared,
         fetchAccount: ((String) async throws -> AccountSnapshot)? = nil,
         latch: RegistrationLatch? = nil,
         evidence: RegistrationEvidence? = nil,
         flewRecently: Bool? = nil) {
        self.api = api
        self.fetchAccount = fetchAccount ?? { try await api.refresh(token: $0) }
        self.latch = latch ?? RegistrationLatch.device()

        // Restore from the Keychain so a signed-in pilot sees their account immediately — offline,
        // and before any network call resolves. Both halves have to be there: the token proves the
        // session, the cached snapshot is what the account screen draws.
        //
        // A token whose snapshot is missing or unreadable stays `.signedOut` here, and the launch
        // `refresh()` repairs it the moment there is a connection. That is a deliberate choice
        // rather than inventing a half-signed-in state for a case that needs a Keychain write to
        // have half-failed: the credential is NOT discarded, so nothing is lost, and the screen
        // simply offers sign-in until the refresh lands.
        if keychain.string(Self.tokenAccount) != nil,
           let data = keychain.data(Self.snapshotAccount),
           let cached = try? Self.cacheDecoder.decode(AccountSnapshot.self, from: data) {
            state = .signedIn(cached)
        }

        // The launch gate. Decided here, once, from the registration latch and from nothing above:
        // not `state`, not the snapshot, not the network. `AccountGate` holds the rules.
        let stored = self.latch.read()

        // Back-fill first. A device that signed in on 1.0 or 1.0.1 has no latch yet, and a restored
        // iPad has only the UserDefaults half of one. Both are registered devices and must not be
        // asked again. `lookup`, never the folded `string()`: the token counts only on a positive
        // `.found`, and a Keychain that would not look is not evidence of anything.
        //
        // And a Keychain that would not look is not a "no" either. On a device coming from 1.0 or
        // 1.0.1 the latch item has never been written, so the Keychain can positively say that one
        // is absent in the same instant it refuses to hand over a token that IS there. Folding that
        // refusal into "no token" would close the gate on a signed-in pilot, so it is kept apart
        // and opens the gate below, the same rule the latch itself lives by.
        var tokenUnknown = false
        let shown: RegistrationEvidence
        if let evidence {
            shown = evidence
        } else {
            var tokenFound = false
            switch keychain.lookup(Self.tokenAccount) {
            case .found:
                tokenFound = true
            case .unavailable:
                tokenUnknown = true
            case .absent:
                break
            }
            shown = RegistrationEvidence(hasEverSignedIn: Self.hasEverSignedIn, tokenFound: tokenFound)
        }
        let registeredByEvidence = AccountGate.shouldRegisterAtLaunch(stored,
                                                                      hasEverSignedIn: shown.hasEverSignedIn,
                                                                      tokenFound: shown.tokenFound)
        let reading = registeredByEvidence ? self.latch.register() : stored
        isDeviceRegistered = registeredByEvidence || reading.isRegistered

        // `registeredByEvidence` opens the gate by itself, whatever the write just did. A latch that
        // would not take the write is tried again at the next launch, from the same evidence.
        var closed = registeredByEvidence ? false : AccountGate.isClosedAtLaunch(reading)

        // The Keychain would not say whether a session is on this device. Unknown is never negative.
        if closed, tokenUnknown { closed = false }

        // Thirty knots inside the last hour: this is a relaunch in flight, or just after one. Do
        // not ask at all. The live speed cannot say so yet, because GPS has not answered this
        // process, which is why the marker is kept across the restart.
        if closed, (flewRecently ?? AccountGate.FlightMarker.flewRecently()) { closed = false }

        #if DEBUG
        // `--account-gate open|closed`, and the two launches that are opened without being asked (a
        // UI test, and the app hosting the unit tests). Skipped when a latch was handed in, so a
        // unit test of this decision meets the decision and not the override.
        if latch == nil,
           let forced = AccountGate.debugClosedOverride(arguments: CommandLine.arguments,
                                                        environment: ProcessInfo.processInfo.environment) {
            closed = forced
        }
        #endif

        // ⚠️ THE ONE PLACE `gateIsOpen` BECOMES `false`. See its declaration.
        if closed {
            gateIsOpen = false
            askedAtLaunch = true
        }
    }

    // MARK: The gate may be opened, never closed

    /// The pilot chose "Continue without signing in". The app opens for this launch, the device is
    /// not registered, and the next launch asks again.
    ///
    /// ⚠️ NO GUARD OF ANY KIND IN HERE. Whether the button is on screen is the sign-in screen's
    /// business (`AccountGate.ExitWatch`). Once a finger is on it, it opens. A check here that could
    /// say no is a button that does nothing, in front of a pilot who may be flying.
    func continueWithoutSigningIn() {
        gateIsOpen = true
    }

    // MARK: Sign in

    func signIn(email: String, password: String) async {
        await perform { try await self.api.signIn(email: email, password: password) }
    }

    func signUp(email: String, password: String, name: String?) async {
        await perform { try await self.api.signUp(email: email, password: password, name: name) }
    }

    func signInWithApple(identityToken: String, nonce: String, fullName: String?) async {
        await perform {
            try await self.api.signInWithApple(identityToken: identityToken,
                                               nonce: nonce,
                                               fullName: fullName)
        }
    }

    func signInWithGoogle() async {
        let flow = WebOAuthSignIn()
        await perform { try await flow.signIn(provider: "google", api: self.api) }
    }

    /// Report a failure raised outside a `perform` block — the Apple button's own error path.
    func report(_ error: Error) {
        let accountError = (error as? AccountError) ?? .badResponse
        if accountError == .cancelled { return }
        errorMessage = accountError.errorDescription
        noteIfUnanswered(accountError)
    }

    /// Remember a sign-in attempt that the service did not meet, so the sign-in screen can offer
    /// the way past it. A wrong password is an answer and does not count by itself; `AccountGate`
    /// decides.
    ///
    /// # But a service that only ever refuses is not meeting the pilot either
    ///
    /// `AccountAPI.hostAnswers()` proves that one public route works. It says nothing about the
    /// sign-in routes, and a fault there can come back as a tidy refusal: a rate limit sent as a
    /// 403, a check in front of the route that rejects every native client, sign-ups switched off.
    /// The app cannot tell those from "wrong password", and it does not have to. After
    /// `refusalsThatOfferTheExit` refusals in one launch the pilot is offered the way past, whatever
    /// the refusals said. Somebody who really has forgotten a password gets the same, which is the
    /// right answer for them too: the reset is on the website, and they have a flight to brief.
    private func noteIfUnanswered(_ error: AccountError) {
        if AccountGate.leavesSignInUnanswered(error) {
            signInWentUnanswered = true
            return
        }
        if case .message = error {
            signInRefusals += 1
            if signInRefusals >= Self.refusalsThatOfferTheExit { signInWentUnanswered = true }
        }
    }

    // MARK: Refresh

    /// Re-read the account. Called on launch and on foreground.
    ///
    /// Silent by design: this runs without the pilot asking, so it must never raise a dialog or
    /// surface an error. The only visible outcome is an updated (or unchanged) account screen.
    func refresh() async {
        // A sign-out the server already demanded while the aircraft was moving. Applied here, at
        // the top, so it lands on the first refresh after the wheels stop even if that refresh then
        // fails for want of a connection — the verdict does not need the network a second time.
        if sessionEndedPendingLanding, !isMoving {
            clearLocalCredential()
            return
        }

        guard let token else { return }
        do {
            let snapshot = try await fetchAccount(token)
            // The pilot may have signed out, or in again, while this was on its way. Then it is about a
            // session that is no longer the one here, and says nothing about this one.
            guard self.token == token else { return }
            cache(snapshot)
            state = .signedIn(snapshot)
            // The server honoured the token after all, so withdraw any pending verdict against it.
            sessionEndedPendingLanding = false
        } catch let error as AccountError where error.invalidatesCredential {
            // A definite negative: signed out on another device, or the session aged out.
            guard self.token == token else { return }      // a late no for an older session
            discardCredentialWhenStopped()
        } catch {
            // Anything else — offline, a 500, a captive portal — leaves the last snapshot alone.
        }
    }

    // MARK: Sign out / delete

    /// The pilot's own sign-out. The sign-in screen comes back at the NEXT launch, never in this one.
    ///
    /// # Refused while the aircraft is moving
    ///
    /// This releases the registration, so the next launch asks for an account again, and the next
    /// launch is not always on the ground: iOS jettisons a backgrounded app in the air as a matter
    /// of routine. The account screen disables the button and says why; this guard is here so the
    /// rule does not depend on a view remembering it.
    ///
    /// # The credential goes first, then the registration
    ///
    /// At the next launch a token that is still on the device outranks a sign-out marker
    /// (`AccountGate.shouldRegisterAtLaunch`). So if this is cut off half-way, the half that is
    /// left reads as "still registered", and nobody is put behind a wall by a sign-out that did not
    /// finish.
    ///
    /// `gateIsOpen` is not touched. Nothing closes the gate in a running session.
    func signOut() async {
        guard !isMoving else {
            errorMessage = Self.waitUntilStopped
            return
        }
        isWorking = true
        if let token { await api.signOut(token: token) }
        clearLocalCredential()
        // Looked at again. The call above can take twenty seconds on a weak link, which is long
        // enough to leave the hold-short and be rolling. Then the session is over, as the pilot
        // asked, and the registration stays: the next launch will not ask, and may be in the air.
        if !isMoving { releaseRegistration() }
        isWorking = false
    }

    /// Delete the account for good.
    ///
    /// In-app account deletion is an App Store requirement, not a courtesy: an app that can create
    /// an account must be able to delete it without sending the pilot to a web form. (The
    /// guideline's subsection number used to be given here from memory; read the live text.) The
    /// server cancels billing first and then cascades the record away — see
    /// `app/api/auth/native/account/route.ts`.
    ///
    /// Refused while the aircraft is moving, and the credential is cleared before the registration
    /// is released, both for the reasons `signOut()` gives. An account will be needed again at the
    /// next launch.
    ///
    /// - Returns: whether the account is gone. `false` sets `errorMessage`, which matters here: a
    ///   half-deleted account that *looks* deleted would keep billing silently. The pilot stays
    ///   signed in, except after a 401: that ends the session like any other 401 (see below), and
    ///   the account is still there to be deleted once they have signed in again.
    func deleteAccount() async -> Bool {
        guard !isMoving else {
            errorMessage = Self.waitUntilStopped
            return false
        }
        // No token to delete with: the session ended, or the Keychain would not hand it over. This
        // used to return false and say nothing, which left a button that did nothing.
        guard let token else {
            errorMessage = "Sign in again to delete your account."
            return false
        }
        isWorking = true
        defer { isWorking = false }

        do {
            try await api.deleteAccount(token: token)
            clearLocalCredential()
            // Looked at again, for the reason given in `signOut()`.
            if !isMoving { releaseRegistration() }
            return true
        } catch let error as AccountError {
            if error.invalidatesCredential {
                // ⚠️ A 401 IS NOT A DELETION. It says this session is dead: aged out, ended from
                // another device, or a server answering 401 to everybody. It does not say the
                // account is gone. This branch used to report it as deleted, which is the "looks
                // deleted, keeps billing" case the note above warns about, and under the account
                // requirement it would also have been the one place a network answer could
                // un-register a device. So it is handled as every other 401 is: the session ends
                // (held until the aircraft stops, if it has started to move), the registration
                // stays, and the pilot is told the deletion did not happen.
                discardCredentialWhenStopped()
                errorMessage = "Sign in again to delete your account."
                return false
            }
            errorMessage = error.errorDescription
            return false
        } catch {
            errorMessage = AccountError.badResponse.errorDescription
            return false
        }
    }

    // MARK: Plumbing

    /// Run a sign-in call, adopt its session, and funnel failures into `errorMessage`.
    private func perform(_ work: @escaping () async throws -> AccountSession) async {
        isWorking = true
        errorMessage = nil
        defer { isWorking = false }

        do {
            adopt(try await work())
        } catch let error as AccountError {
            if error == .cancelled { return }
            errorMessage = error.errorDescription
            noteIfUnanswered(error)
        } catch {
            errorMessage = AccountError.badResponse.errorDescription
            noteIfUnanswered(.badResponse)
        }
    }

    /// Internal rather than private for the same reason as `isMoving` and `clearLocalCredential`:
    /// the API behind this store is a concrete struct, so no test can make a sign-in succeed, and
    /// this is the one path that registers a device and opens a closed gate.
    func adopt(_ session: AccountSession) {
        keychain.set(Self.tokenAccount, string: session.token)
        cache(session.snapshot)
        state = .signedIn(session.snapshot)
        errorMessage = nil
        sessionEndedPendingLanding = false
        UserDefaults.standard.set(true, forKey: Self.hasEverSignedInKey)

        // The device has registered. Written to both stores and read back, because the Bool a
        // Keychain write returns can say yes for a write that did not land.
        if !latch.register().isRegistered {
            NSLog("Obelisk: signed in, but neither store kept the registration. "
                  + "It is written again at the next launch.")
        }
        // Unconditional, both of them. A wall is never kept up after a successful sign-in, whatever
        // the writes above did: the pilot did what was asked.
        isDeviceRegistered = true
        gateIsOpen = true
    }

    /// The pilot's own sign-out or deletion: the next launch asks for an account again.
    ///
    /// Called only from `signOut()` and `deleteAccount()`, and only after the credential is gone.
    /// ⚠️ NEVER from `clearLocalCredential()` or anything a 401 reaches: the server ending a session
    /// must not un-register the device.
    private func releaseRegistration() {
        let reading = latch.release()
        isDeviceRegistered = false
        if !AccountGate.isClosedAtLaunch(reading) {
            // Not an error. A Keychain that will not answer keeps the gate open, which is the safe
            // direction, and is what every unsigned simulator build does.
            NSLog("Obelisk: signed out, but a store did not take the change or did not answer. "
                  + "The sign-in screen will not come back at the next launch.")
        }
    }

    /// Whether an account has EVER been used on this device. Two things read it:
    ///
    /// - `SignInView`, to choose which half of the sign-in screen opens first;
    /// - `init` above, as evidence for the registration back-fill
    ///   (`AccountGate.shouldRegisterAtLaunch`). A device that signed in on 1.0 or 1.0.1 has this
    ///   bit and no latch, and this is how it is recognised and not asked again. It can only ever
    ///   register a device. It is never read as a reason to close the gate.
    ///
    /// ⚠️ UserDefaults, NOT the Keychain, and deliberately NEVER cleared by `signOut` or
    /// `clearLocalCredential`. It is not a credential and it is not a claim about who the pilot
    /// is — it is one bit saying "this device has seen a sign-in before", which is exactly the
    /// question `SignInView` needs answered and exactly the question the Keychain cannot answer
    /// once the credential has been wiped. Keeping it out of the Keychain also keeps it out of the
    /// one place where a stale entry would matter.
    ///
    /// Because it is never cleared, it cannot by itself tell a pilot who signed out from one whose
    /// session the server ended. The latch's `released` value is what records the first, and the
    /// back-fill stands down once that is on record.
    private static let hasEverSignedInKey = "atc.account.hasEverSignedIn"

    /// True once any sign-in has succeeded on this device.
    static var hasEverSignedIn: Bool {
        UserDefaults.standard.bool(forKey: hasEverSignedInKey)
    }

    /// Test seam — the flag outlives a store instance, so a test that does not reset it leaks into
    /// the next one.
    static func resetHasEverSignedInForTests() {
        UserDefaults.standard.removeObject(forKey: hasEverSignedInKey)
    }

    private func cache(_ snapshot: AccountSnapshot) {
        if let data = try? Self.cacheEncoder.encode(snapshot) {
            keychain.set(Self.snapshotAccount, data)
        }
    }

    /// Whether the aircraft is moving, with an uninstrumented store reading as stopped.
    ///
    /// That polarity is the opposite of the one `Entitlements` uses for a missing record, and
    /// deliberately so. There, an absent entitlement must not be read as "paid". Here, an absent
    /// *motion* reading means no flying surface ever told us anything — a simulator, a unit test, a
    /// desk — and treating that as "airborne" would make a revoked session un-revokable in every
    /// build that forgot to wire the provider, and would refuse Sign out and Delete account there
    /// for good. The real app wires it one line below the battery provider it copies.
    ///
    /// Positive motion only, and it stays that way. The sign-in screen's question, "is the aircraft
    /// provably parked?", is a different one with the opposite polarity, and it has its own answer
    /// in `AccountGate.ExitWatch`. Do not make this one do both.
    ///
    /// Internal rather than private so `AccountSignOutTests` can drive this path directly. The API
    /// struct behind this store is concrete, so there is no fake to stand a 401 up with; the policy
    /// is still worth a test, and `@testable import` reaches internal but not private.
    var isMoving: Bool { isMovingProvider?() == true }

    /// Honour a definite 401 — but not with the aircraft in motion.
    ///
    /// # Why a definite negative still waits
    ///
    /// `EntitlementCurrency.grants` already argues the general case: a verification *failure* must
    /// never downgrade a pilot, because *"a paying pilot at FL080 with no signal loses the
    /// sectional under the aircraft for a billing reason."* A 401 is not that case — it is the
    /// server saying no, and the fail-open rule does not cover it.
    ///
    /// It still waits, for a narrower reason. The 401 arrives on a refresh the pilot did not ask
    /// for (launch, and every `scenePhase == .active`), so the trigger is backgrounding the app at
    /// altitude and coming back — and the credential is discarded at the one moment the pilot is
    /// least able to do anything about it. Deferring costs nothing: the token is already dead
    /// server-side, so nothing is being kept *usable*, only on screen. What it buys is that no
    /// pilot watches their account evaporate in the air, and — once M3 makes the account feed the
    /// gate — that the cached entitlement riding on it stays put until the aircraft is stopped.
    ///
    /// Explicit sign-out and account deletion do NOT come through here. They are not held for
    /// later, they are refused while the aircraft is moving, and the pilot is told so
    /// (`waitUntilStopped`).
    ///
    /// Nor does this touch the registration. It ends a session. The device stays registered, and
    /// the launch gate stays open at every launch after it.
    func discardCredentialWhenStopped() {
        guard !isMoving else {
            sessionEndedPendingLanding = true
            return
        }
        clearLocalCredential()
    }

    /// Forget the credential on this device. Deliberately a bounded, named list — `KeychainBox`
    /// has no wildcard delete, for the reason its own comment gives.
    ///
    /// ⚠️ THE TOKEN AND THE SNAPSHOT, AND NOTHING ELSE. The registration latch is kept under the
    /// same Keychain service and is not on this list on purpose: a 401 comes through here, and a
    /// 401 that could clear the latch is the server putting a sign-in wall in front of a pilot.
    ///
    /// Internal for the same reason as `isMoving` above: `AccountSignOutTests` calls it in `setUp`
    /// so each test starts from a known credential-free state without making a network call.
    func clearLocalCredential() {
        keychain.remove(accounts: [Self.tokenAccount, Self.snapshotAccount])
        state = .signedOut
        sessionEndedPendingLanding = false
    }

    // The cache is our own format on both ends, so plain `.iso8601` is enough — unlike
    // `AccountAPI`, which has to cope with the fractional seconds `Date.toISOString()` emits.
    private static let cacheEncoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }()

    private static let cacheDecoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }()
}
