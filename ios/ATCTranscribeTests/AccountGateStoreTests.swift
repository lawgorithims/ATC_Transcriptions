import XCTest
import Security
@testable import ATCTranscribe

/// The Keychain half of a registration latch, for a test: what a read answers, whether a write
/// lands, and how many writes were tried. Same shape as the fake in `InstallIdentityFallbackTests`.
private final class GateStoreKeychain: KeychainStoring {
    var answer: KeychainBox.Lookup
    let acceptsWrites: Bool
    private(set) var writes = 0

    init(_ answer: KeychainBox.Lookup, acceptsWrites: Bool = true) {
        self.answer = answer
        self.acceptsWrites = acceptsWrites
    }

    func lookup(_ account: String) -> KeychainBox.Lookup { answer }

    func set(_ account: String, string value: String) -> Bool {
        writes += 1
        guard acceptsWrites else { return false }
        answer = .found(Data(value.utf8))
        return true
    }
}

/// The account requirement, as `AccountStore` applies it: what the launch gate does with a latch,
/// and what a running session may and may not do to it afterwards.
///
/// `AccountGateTests` covers the policy as pure functions. These cover the wiring, because the
/// wiring is where a lockout would come from: a 401 that reached the latch, a sign-out that closed
/// the gate in the session it was tapped in, a back-fill that read the folded Keychain accessor.
///
/// # Every store here is the test's own
///
/// Each store is built with an injected latch (a private `UserDefaults` suite and a fake Keychain),
/// injected evidence and an injected `flewRecently`. Two things follow. Nothing here reads or
/// writes this simulator's real latch, which the UI tests and hand runs share. And the debug
/// override that opens the gate for the app hosting these tests is skipped, because it applies only
/// when no latch was handed in, so each test meets the real decision.
///
/// The session's own Keychain items are still the simulator's real ones: `AccountStore` keeps them
/// in a private `KeychainBox`. `setUp` purges them, as `AccountSignOutTests` does, so `signOut()`
/// and `refresh()` find no token and make no network call.
///
/// Two kinds of test here do touch what the simulator really holds, and clean up after themselves.
/// `testWithNoEvidenceHandedInTheDeviceIsRead` hands in no evidence on purpose, so it READS the
/// real `hasEverSignedIn` bit and the real token item. The tests that call `adopt(_:)` WRITE the
/// real bit, and on a signed build the real token and snapshot; `setUp`, `tearDown` and their own
/// `defer`s clear all three.
///
/// # What is not here
///
/// A sign-in over the network. `AccountAPI` is a concrete struct with its own `URLSession`, so
/// nothing in a test can make it return a session. What a successful sign-in DOES is `adopt(_:)`,
/// which is internal for exactly this reason and is called directly below. A real 401 cannot be
/// produced either; that path is driven the way `AccountSignOutTests` drives it, through
/// `discardCredentialWhenStopped()` and `clearLocalCredential()`, which is everything a 401 calls.
@MainActor
final class AccountGateStoreTests: XCTestCase {

    private var suite = ""
    private var defaults: UserDefaults!

    override func setUpWithError() throws {
        suite = "account-gate-store-\(UUID().uuidString)"
        defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        AccountStore.resetHasEverSignedInForTests()
        // Purge the simulator's real credential, offline. See the type's note.
        launch(latch(GateStoreKeychain(.absent))).clearLocalCredential()
    }

    override func tearDownWithError() throws {
        AccountStore.resetHasEverSignedInForTests()
        UserDefaults.standard.removePersistentDomain(forName: suite)
    }

    // MARK: helpers

    private func latch(_ keychain: GateStoreKeychain) -> RegistrationLatch {
        RegistrationLatch(defaults: defaults, keychain: keychain)
    }

    /// The app starting, over `latch`. With no arguments the device shows nothing about an account
    /// and has not flown lately.
    private func launch(_ latch: RegistrationLatch,
                        hasEverSignedIn: Bool = false,
                        tokenFound: Bool = false,
                        flewRecently: Bool = false) -> AccountStore {
        AccountStore(latch: latch,
                     evidence: AccountStore.RegistrationEvidence(hasEverSignedIn: hasEverSignedIn,
                                                                 tokenFound: tokenFound),
                     flewRecently: flewRecently)
    }

    private func reading(_ defaults: RegistrationLatch.Answer,
                         _ keychain: RegistrationLatch.Answer) -> RegistrationLatch.Reading {
        RegistrationLatch.Reading(defaults: defaults, keychain: keychain)
    }

    // MARK: The launch decision

    func testAFreshDeviceStartsClosed() {
        let latch = self.latch(GateStoreKeychain(.absent))
        let store = launch(latch)

        XCTAssertFalse(store.gateIsOpen, "both stores looked and hold nothing: this device has never registered")
        XCTAssertFalse(store.isDeviceRegistered)
        XCTAssertFalse(store.signInWentUnanswered)
        XCTAssertEqual(latch.read(), reading(.absent, .absent), "deciding the gate writes nothing")
    }

    func testARegisteredDeviceOpens() {
        let latch = self.latch(GateStoreKeychain(.absent))
        latch.register()
        let store = launch(latch)

        XCTAssertTrue(store.gateIsOpen)
        XCTAssertTrue(store.isDeviceRegistered)
    }

    /// A restored iPad: the UserDefaults copy came across in the backup, the Keychain item did not.
    func testEitherStoreSayingRegisteredOpensAndHealsTheOther() {
        defaults.set(RegistrationLatch.registeredValue, forKey: RegistrationLatch.defaultsKey)
        let restored = latch(GateStoreKeychain(.absent))
        XCTAssertTrue(launch(restored).gateIsOpen)
        XCTAssertEqual(restored.read(), reading(.registered, .registered), "the Keychain copy is written back")

        // And the other way round: delete-and-reinstall keeps the Keychain item and loses the defaults.
        defaults.removeObject(forKey: RegistrationLatch.defaultsKey)
        let reinstalled = latch(GateStoreKeychain(.found(Data(RegistrationLatch.registeredValue.utf8))))
        let store = launch(reinstalled)
        XCTAssertTrue(store.gateIsOpen)
        XCTAssertTrue(store.isDeviceRegistered)
        XCTAssertEqual(reinstalled.read(), reading(.registered, .registered))
    }

    /// ⚠️ UNKNOWN IS NEVER NEGATIVE. An unsigned build answers -34018 to everything and a device not
    /// unlocked since boot answers -25308. Neither is "not registered", so neither closes the gate.
    func testAKeychainThatWillNotAnswerOpens() {
        for status in [errSecMissingEntitlement, errSecInteractionNotAllowed] {
            let keychain = GateStoreKeychain(.unavailable(status), acceptsWrites: false)
            let store = launch(latch(keychain))

            XCTAssertTrue(store.gateIsOpen, "\(status): could not find out is not the same as no")
            XCTAssertFalse(store.isDeviceRegistered, "open, but nothing says this device registered")
            XCTAssertEqual(keychain.writes, 0, "a Keychain that would not look is not written to")
        }
    }

    /// The same, after the pilot signed out on such a build: the sign-out is on record in
    /// UserDefaults, the Keychain still will not answer, and the gate still does not close.
    func testAKeychainThatWillNotAnswerOpensEvenAfterASignOut() {
        defaults.set(RegistrationLatch.releasedValue, forKey: RegistrationLatch.defaultsKey)
        let keychain = GateStoreKeychain(.unavailable(errSecMissingEntitlement), acceptsWrites: false)
        let store = launch(latch(keychain), hasEverSignedIn: true)

        XCTAssertTrue(store.gateIsOpen)
        XCTAssertFalse(store.isDeviceRegistered, "the sign-out stands: the device is not back-filled")
    }

    func testAValueThisCodeNeverWroteOpens() {
        defaults.set(true, forKey: RegistrationLatch.defaultsKey)
        XCTAssertTrue(launch(latch(GateStoreKeychain(.absent))).gateIsOpen,
                      "a Bool where a String belongs is unknown, and unknown opens")

        defaults.removeObject(forKey: RegistrationLatch.defaultsKey)
        XCTAssertTrue(launch(latch(GateStoreKeychain(.found(Data("something else".utf8))))).gateIsOpen)
    }

    // MARK: The back-fill

    /// A device that signed in on 1.0 or 1.0.1 has no latch. It is a registered device.
    func testADeviceThatSignedInBeforeTheLatchExistedIsRegisteredAndOpens() {
        let latch = self.latch(GateStoreKeychain(.absent))
        let store = launch(latch, hasEverSignedIn: true)

        XCTAssertTrue(store.gateIsOpen)
        XCTAssertTrue(store.isDeviceRegistered)
        XCTAssertEqual(latch.read(), reading(.registered, .registered), "and both stores now say so")
    }

    func testASessionTokenOnTheDeviceRegistersItAndOpens() {
        let latch = self.latch(GateStoreKeychain(.absent))
        let store = launch(latch, tokenFound: true)

        XCTAssertTrue(store.gateIsOpen)
        XCTAssertTrue(store.isDeviceRegistered)
        XCTAssertEqual(latch.read(), reading(.registered, .registered))
    }

    /// The back-fill opens the gate by itself. If a store will not take the write, the device is
    /// still not asked, and the same evidence is there to try again with at the next launch.
    func testTheBackFillOpensEvenWhenTheKeychainRefusesTheWrite() {
        let keychain = GateStoreKeychain(.absent, acceptsWrites: false)
        let store = launch(latch(keychain), hasEverSignedIn: true)

        XCTAssertTrue(store.gateIsOpen)
        XCTAssertTrue(store.isDeviceRegistered)
        XCTAssertEqual(keychain.writes, 1, "it was tried")
    }

    /// A sign-out that was cut off after the marker was written and before the credential went: a
    /// live credential outranks the marker, so the pilot is not behind a wall while signed in.
    func testATokenOutranksASignOutMarker() {
        let latch = self.latch(GateStoreKeychain(.absent))
        latch.release()
        let store = launch(latch, hasEverSignedIn: true, tokenFound: true)

        XCTAssertTrue(store.gateIsOpen)
        XCTAssertTrue(store.isDeviceRegistered)
        XCTAssertEqual(latch.read(), reading(.registered, .registered))
    }

    /// The pilot signed out, and nothing but the never-cleared "has signed in before" bit is left.
    /// That bit must not undo the sign-out.
    func testHavingSignedInBeforeDoesNotUndoASignOut() {
        let latch = self.latch(GateStoreKeychain(.absent))
        latch.release()
        let store = launch(latch, hasEverSignedIn: true)

        XCTAssertFalse(store.gateIsOpen, "the pilot's own sign-out brings the sign-in screen back")
        XCTAssertFalse(store.isDeviceRegistered)
        XCTAssertEqual(latch.read(), reading(.released, .released))
    }

    /// With no evidence handed in, the store reads the device: the `hasEverSignedIn` bit, and the
    /// token through `lookup`. `setUp` purged the token, so in a signed build it reads as absent and
    /// a fresh device starts closed.
    ///
    /// In an unsigned build the Keychain answers -34018 to that lookup, and "would not say whether
    /// a session is here" opens the gate, as it must: unknown is never negative. So what this
    /// asserts depends on whether this host's Keychain answers, and it says so rather than skipping,
    /// because the unsigned half is the half that proves a refusal is not read as "no token".
    func testWithNoEvidenceHandedInTheDeviceIsRead() {
        let keychainAnswers: Bool
        if case .unavailable = KeychainBox(service: "com.flycommsight.atctranscribe.account")
            .lookup("session-token") {
            keychainAnswers = false
        } else {
            keychainAnswers = true
        }
        let never = latch(GateStoreKeychain(.absent))
        XCTAssertEqual(AccountStore(latch: never, flewRecently: false).gateIsOpen, !keychainAnswers,
                       "no bit and no token found closes the gate; a Keychain that would not look "
                       + "for the token opens it")
        XCTAssertEqual(never.read(), reading(.absent, .absent), "either way, nothing is written")

        UserDefaults.standard.set(true, forKey: "atc.account.hasEverSignedIn")
        let before = latch(GateStoreKeychain(.absent))
        let store = AccountStore(latch: before, flewRecently: false)
        XCTAssertTrue(store.gateIsOpen)
        XCTAssertTrue(store.isDeviceRegistered)
        XCTAssertEqual(before.read(), reading(.registered, .registered))
    }

    // MARK: Flying

    /// Thirty knots inside the last hour: a relaunch in the air, before GPS has answered the new
    /// process. The sign-in screen is not shown at all. Nothing is written, so the next launch on
    /// the ground asks.
    func testHavingFlownInTheLastHourOpens() {
        let latch = self.latch(GateStoreKeychain(.absent))
        let store = launch(latch, flewRecently: true)

        XCTAssertTrue(store.gateIsOpen)
        XCTAssertFalse(store.isDeviceRegistered, "open for this launch, not registered")
        XCTAssertEqual(latch.read(), reading(.absent, .absent))
        XCTAssertFalse(launch(latch).gateIsOpen, "and the next launch, not having flown, asks")
    }

    // MARK: Continue without signing in

    func testContinueWithoutSigningInOpensAndDoesNotRegister() {
        let latch = self.latch(GateStoreKeychain(.absent))
        let store = launch(latch)
        XCTAssertFalse(store.gateIsOpen)

        store.continueWithoutSigningIn()

        XCTAssertTrue(store.gateIsOpen)
        XCTAssertFalse(store.isDeviceRegistered)
        XCTAssertFalse(store.isSignedIn)
        XCTAssertEqual(latch.read(), reading(.absent, .absent), "continuing is not registering")
        XCTAssertFalse(launch(latch).gateIsOpen, "so the next launch asks again")
    }

    /// The button never refuses. Whether it is on screen is `AccountGate.ExitWatch`'s business.
    func testContinueWithoutSigningInOpensWhateverElseIsTrue() {
        let store = launch(latch(GateStoreKeychain(.absent)))
        store.isMovingProvider = { false }

        store.continueWithoutSigningIn()
        XCTAssertTrue(store.gateIsOpen, "parked, and nothing has gone wrong: it still opens")

        store.continueWithoutSigningIn()
        XCTAssertTrue(store.gateIsOpen, "and a second tap changes nothing")
    }

    // MARK: A sign-in that the service did not meet

    func testAnUnansweredSignInIsRememberedForTheLaunch() {
        let store = launch(latch(GateStoreKeychain(.absent)))

        store.report(AccountError.message("Incorrect email or password."))
        XCTAssertFalse(store.signInWentUnanswered, "a wrong password is an answer")
        store.report(AccountError.cancelled)
        XCTAssertFalse(store.signInWentUnanswered, "backing out of the sheet is not a failure")

        store.report(AccountError.offline)
        XCTAssertTrue(store.signInWentUnanswered)
        XCTAssertEqual(store.errorMessage, "No connection. Try again when you're back online.")

        store.report(AccountError.message("Incorrect email or password."))
        XCTAssertTrue(store.signInWentUnanswered, "a later answer does not take it back")
        XCTAssertFalse(store.gateIsOpen, "it offers the exit; taking it is the pilot's tap")
    }

    /// A service that only ever refuses is not meeting the pilot either.
    ///
    /// The host check proves one public route works. A fault in the sign-in routes can come back
    /// as a tidy refusal the app cannot tell from "wrong password", and a wall that only that
    /// server can take down is a wall on the ramp with a flight to brief. So the third refusal in a
    /// launch offers the way past. If this fails in the other direction (the exit after one wrong
    /// password), the requirement is not a requirement.
    func testThreeRefusalsInOneLaunchOfferTheWayPast() {
        let store = launch(latch(GateStoreKeychain(.absent)))
        XCTAssertEqual(AccountStore.refusalsThatOfferTheExit, 3)

        store.report(AccountError.message("Incorrect email or password."))
        store.report(AccountError.message("Incorrect email or password."))
        XCTAssertFalse(store.signInWentUnanswered, "two wrong passwords are two answers")
        store.report(AccountError.cancelled)
        XCTAssertFalse(store.signInWentUnanswered, "backing out is not a refusal and is not counted")

        store.report(AccountError.message("That sign-in option isn't available right now. Try email instead."))
        XCTAssertTrue(store.signInWentUnanswered, "the third refusal, whatever it said")
        XCTAssertFalse(store.gateIsOpen, "it offers the exit; taking it is the pilot's tap")
    }

    /// The two things that come up by themselves at launch need to know the sign-in screen was up.
    func testTheStoreRemembersThatTheSignInScreenWasUpAtLaunch() {
        let asked = launch(latch(GateStoreKeychain(.absent)))
        XCTAssertTrue(asked.askedAtLaunch)
        asked.continueWithoutSigningIn()
        XCTAssertTrue(asked.askedAtLaunch, "it is about how the launch began, and is never cleared")

        let registered = latch(GateStoreKeychain(.absent))
        registered.register()
        XCTAssertFalse(launch(registered).askedAtLaunch, "a registered device was never asked")
        XCTAssertFalse(launch(latch(GateStoreKeychain(.absent)), flewRecently: true).askedAtLaunch,
                       "nor was one that was flying inside the last hour")
    }

    func testAServerFaultAndAnErrorOfAnotherKindBothCountAsUnanswered() {
        let faulted = launch(latch(GateStoreKeychain(.absent)))
        faulted.report(AccountError.badResponse)
        XCTAssertTrue(faulted.signInWentUnanswered)

        let other = launch(latch(GateStoreKeychain(.absent)))
        other.report(URLError(.timedOut))
        XCTAssertTrue(other.signInWentUnanswered, "anything that is not an AccountError is a bad response")
    }

    /// What `AccountAPI` calls each refusal, because that decides which side of the line above it
    /// falls on. Only the server's own `{ "error": ... }` on a 4xx keeps the wall standing, and
    /// only for the first two in a launch (`testThreeRefusalsInOneLaunchOfferTheWayPast`).
    func testOnlyTheServersOwnRefusalIsAMessage() {
        let ours = Data(#"{"error":"That email is already registered."}"#.utf8)
        let page = Data("<html><body>502 Bad Gateway</body></html>".utf8)

        for status in [400, 401, 403, 409, 422] {
            XCTAssertEqual(AccountAPI.failure(status: status, data: ours, hadToken: false),
                           .message("That email is already registered."), "\(status)")
        }
        XCTAssertEqual(AccountAPI.failure(status: 401, data: ours, hadToken: true), .unauthorized)

        // The server is broken, or is refusing the retry itself. Not the pilot's to fix.
        for status in [408, 429, 500, 502, 503, 504] {
            XCTAssertEqual(AccountAPI.failure(status: status, data: ours, hadToken: false), .badResponse, "\(status)")
        }
        // A refusal that is not ours: a proxy's page, an empty body, a body with no message.
        for body in [page, Data(), Data("{}".utf8), Data(#"{"error":""}"#.utf8), Data(#"{"error":"  "}"#.utf8)] {
            XCTAssertEqual(AccountAPI.failure(status: 403, data: body, hadToken: false), .badResponse)
        }
        XCTAssertEqual(AccountAPI.failure(status: 302, data: ours, hadToken: false), .badResponse)

        XCTAssertNil(AccountAPI.failure(status: 200, data: page, hadToken: false))
        XCTAssertNil(AccountAPI.failure(status: 204, data: Data(), hadToken: true))

        XCTAssertTrue(AccountGate.leavesSignInUnanswered(.badResponse))
        XCTAssertFalse(AccountGate.leavesSignInUnanswered(.message("That email is already registered.")))
    }

    // MARK: A sign-in registers the device

    /// What the server hands back for a sign-in, with nothing in it that matters to the gate.
    private var session: AccountSession {
        AccountSession(
            token: "test-session-token",
            expiresAt: Date(timeIntervalSince1970: 0),
            user: AccountUser(id: "u", email: "pilot@example.com", name: nil, emailVerified: true,
                              createdAt: Date(timeIntervalSince1970: 0)),
            entitlement: AccountEntitlement(tier: "none", active: false, status: nil, trialing: false,
                                            trialDaysLeft: nil, currentPeriodEnd: nil,
                                            cancelAtPeriodEnd: false, source: nil))
    }

    /// THE PATH THE WHOLE REQUIREMENT EXISTS FOR: a pilot at the sign-in screen signs in, the
    /// screen goes, and the device is registered in both stores so it is never asked again.
    ///
    /// If this fails, either a successful sign-in leaves the pilot looking at the sign-in screen,
    /// or the registration is not kept and the screen is back at every launch.
    func testASuccessfulSignInOpensTheGateAndRegistersTheDevice() {
        let latch = self.latch(GateStoreKeychain(.absent))
        let store = launch(latch)
        XCTAssertFalse(store.gateIsOpen, "precondition: this device starts at the sign-in screen")
        // `adopt` writes the session to this simulator's real Keychain; take it away afterwards.
        defer { store.clearLocalCredential() }

        store.adopt(session)

        XCTAssertTrue(store.gateIsOpen, "signed in, and the sign-in screen is still up")
        XCTAssertTrue(store.isDeviceRegistered)
        XCTAssertTrue(store.isSignedIn)
        XCTAssertEqual(latch.read(), reading(.registered, .registered),
                       "a sign-in must be written to both stores, or the next launch asks again")
        XCTAssertTrue(launch(latch).gateIsOpen, "and the next launch does not ask")
    }

    /// The gate opens for a pilot who signed in even when the Keychain refuses the registration.
    /// They did what was asked; a Keychain that refused the write is not their problem this launch.
    ///
    /// This is the Keychain half only. The UserDefaults half still takes the write here, so the
    /// latch does read `registered` afterwards, and the branch in `adopt` for NEITHER store keeping
    /// it is not reached by any test. `gateIsOpen` is set unconditionally there, so the assertion
    /// would hold in that case too; covering it needs a UserDefaults that drops writes.
    func testASuccessfulSignInOpensTheGateEvenWhenTheKeychainRefusesTheRegistration() {
        let keychain = GateStoreKeychain(.absent, acceptsWrites: false)
        let store = launch(latch(keychain))
        defer { store.clearLocalCredential() }

        store.adopt(session)

        XCTAssertTrue(store.gateIsOpen, "a wall is never kept up after a successful sign-in")
        XCTAssertGreaterThan(keychain.writes, 0, "the Keychain copy was at least tried")
    }

    /// Signing in again after the pilot's own sign-out writes over the marker that sign-out left.
    func testSigningInAgainAfterASignOutRegistersAgain() {
        let latch = self.latch(GateStoreKeychain(.absent))
        latch.release()
        let store = launch(latch)
        XCTAssertFalse(store.gateIsOpen, "precondition: a released device is asked at launch")
        defer { store.clearLocalCredential() }

        store.adopt(session)

        XCTAssertEqual(latch.read(), reading(.registered, .registered))
        XCTAssertTrue(store.gateIsOpen)
    }

    // MARK: The server ends a session. It does not un-register the device.

    /// ⚠️ THE ONE THIS WHOLE DESIGN IS FOR. A 401 clears the credential and leaves the latch alone,
    /// so the next launch, at the next airport, with no signal, does not ask.
    func testAServerRefusalLeavesTheDeviceRegistered() {
        let latch = self.latch(GateStoreKeychain(.absent))
        latch.register()
        let store = launch(latch)
        store.isMovingProvider = { false }

        store.discardCredentialWhenStopped()

        XCTAssertFalse(store.isSignedIn, "the session is over")
        XCTAssertTrue(store.gateIsOpen)
        XCTAssertTrue(store.isDeviceRegistered, "the device is as registered as it was")
        XCTAssertEqual(latch.read(), reading(.registered, .registered))
        XCTAssertTrue(launch(latch).gateIsOpen, "and the next launch does not ask")
    }

    /// The same refusal reaching a pilot in the air: held until the wheels stop, applied on the
    /// first refresh after that, and the latch untouched all the way through.
    func testARefusalHeldUntilLandingLeavesTheDeviceRegisteredToo() async {
        let latch = self.latch(GateStoreKeychain(.absent))
        latch.register()
        let store = launch(latch)
        var moving = true
        store.isMovingProvider = { moving }

        store.discardCredentialWhenStopped()
        XCTAssertTrue(store.sessionEndedPendingLanding)
        XCTAssertEqual(latch.read(), reading(.registered, .registered))

        moving = false
        await store.refresh()

        XCTAssertFalse(store.sessionEndedPendingLanding)
        XCTAssertTrue(store.gateIsOpen)
        XCTAssertTrue(store.isDeviceRegistered)
        XCTAssertEqual(latch.read(), reading(.registered, .registered))
        XCTAssertTrue(launch(latch).gateIsOpen)
    }

    func testClearingTheCredentialDoesNotTouchTheLatch() {
        let keychain = GateStoreKeychain(.absent)
        let latch = self.latch(keychain)
        latch.register()
        let writes = keychain.writes
        let store = launch(latch)

        store.clearLocalCredential()
        store.clearLocalCredential()

        XCTAssertEqual(latch.read(), reading(.registered, .registered))
        XCTAssertEqual(keychain.writes, writes, "nor does a routine launch rewrite a latch that is already right")
    }

    // MARK: The pilot's own sign-out and deletion

    func testSigningOutReleasesTheLatchAndTheNextLaunchAsks() async {
        let latch = self.latch(GateStoreKeychain(.absent))
        latch.register()
        let store = launch(latch, hasEverSignedIn: true)
        store.isMovingProvider = { false }

        await store.signOut()

        XCTAssertEqual(latch.read(), reading(.released, .released))
        XCTAssertFalse(store.isDeviceRegistered)
        XCTAssertNil(store.errorMessage)
        XCTAssertTrue(store.gateIsOpen, "NOT in this session: nothing closes the gate once the app is open")

        XCTAssertFalse(launch(latch, hasEverSignedIn: true).gateIsOpen,
                       "the sign-in screen comes back the next time the app opens")
    }

    func testSigningOutIsRefusedWhileMovingAndTheLatchStays() async {
        let latch = self.latch(GateStoreKeychain(.absent))
        latch.register()
        let store = launch(latch)
        store.isMovingProvider = { true }

        await store.signOut()

        XCTAssertEqual(store.errorMessage, AccountStore.waitUntilStopped)
        XCTAssertEqual(latch.read(), reading(.registered, .registered),
                       "a sign-out in the air would put the sign-in screen in front of a relaunch in the air")
        XCTAssertTrue(store.isDeviceRegistered)
        XCTAssertTrue(launch(latch).gateIsOpen)
    }

    func testDeletingIsRefusedWhileMovingAndTheLatchStays() async {
        let latch = self.latch(GateStoreKeychain(.absent))
        latch.register()
        let store = launch(latch)
        store.isMovingProvider = { true }

        let deleted = await store.deleteAccount()

        XCTAssertFalse(deleted)
        XCTAssertEqual(store.errorMessage, AccountStore.waitUntilStopped)
        XCTAssertEqual(latch.read(), reading(.registered, .registered))
    }

    /// Deleting needs a session. Without one nothing was deleted, so nothing is released.
    func testADeletionThatDidNotHappenReleasesNothing() async {
        let latch = self.latch(GateStoreKeychain(.absent))
        latch.register()
        let store = launch(latch)

        let deleted = await store.deleteAccount()

        XCTAssertFalse(deleted)
        XCTAssertEqual(store.errorMessage, "Sign in again to delete your account.")
        XCTAssertEqual(latch.read(), reading(.registered, .registered))
        XCTAssertTrue(store.isDeviceRegistered)
    }

    // MARK: Decided once, and it only ever opens

    /// ⚠️ NOTHING AFTER `init` CLOSES THE GATE. Everything a running session can do to this store,
    /// one after another, on a device that started open. A wall that drops here drops over a map
    /// somebody is flying with.
    func testNothingAfterLaunchClosesAnOpenGate() async {
        let latch = self.latch(GateStoreKeychain(.absent))
        latch.register()
        let store = launch(latch)
        var moving = true
        store.isMovingProvider = { moving }
        XCTAssertTrue(store.gateIsOpen)

        store.discardCredentialWhenStopped()
        XCTAssertTrue(store.gateIsOpen, "a 401 in the air")
        await store.refresh()
        XCTAssertTrue(store.gateIsOpen, "a refresh in the air")
        await store.signOut()
        XCTAssertTrue(store.gateIsOpen, "a sign-out refused in the air")

        moving = false
        await store.refresh()
        XCTAssertTrue(store.gateIsOpen, "the held 401 applied on the ground")
        store.discardCredentialWhenStopped()
        XCTAssertTrue(store.gateIsOpen, "a 401 on the ground")
        store.clearLocalCredential()
        XCTAssertTrue(store.gateIsOpen, "the credential cleared")
        store.report(AccountError.offline)
        store.report(AccountError.badResponse)
        store.report(AccountError.unauthorized)
        store.report(AccountError.message("Incorrect email or password."))
        XCTAssertTrue(store.gateIsOpen, "a sign-in that failed every way it can")
        _ = await store.deleteAccount()
        XCTAssertTrue(store.gateIsOpen, "a deletion with no session")
        await store.signOut()
        XCTAssertTrue(store.gateIsOpen, "the pilot's own sign-out, which re-arms the NEXT launch only")
        await store.refresh()
        XCTAssertTrue(store.gateIsOpen, "a refresh after signing out")

        XCTAssertEqual(latch.read(), reading(.released, .released))
    }

    /// The same for a gate the pilot opened with "Continue without signing in".
    func testNothingClosesAGateThePilotContinuedPast() async {
        let store = launch(latch(GateStoreKeychain(.absent)))
        store.isMovingProvider = { false }
        store.continueWithoutSigningIn()

        store.discardCredentialWhenStopped()
        store.clearLocalCredential()
        await store.refresh()
        store.report(AccountError.offline)
        await store.signOut()
        _ = await store.deleteAccount()

        XCTAssertTrue(store.gateIsOpen)
    }
}
