import XCTest
@testable import ATCTranscribe

/// What it takes to sign a pilot out, and what it does not.
///
/// The rule these assert is a safety rule, not a commercial one: once signed in, a pilot stays
/// signed in until the aircraft is stopped, whoever asked. The 401 that would end a session
/// arrives on a refresh nobody asked for — launch, and every `scenePhase == .active` — so without
/// the deferral the trigger is backgrounding the app at altitude and coming back to find the
/// account gone. The pilot's own Sign out and Delete account are refused while moving, because
/// each one now brings the sign-in screen back at the next launch, and the next launch can be in
/// the air. `AccountStore`'s header has the longer argument.
///
/// These drive `discardCredentialWhenStopped()` directly rather than through a stubbed server.
/// `AccountAPI` is a concrete struct with no protocol in front of it, so there is no fake to raise
/// a real 401 with; the policy is the part worth pinning down, and it is reachable.
@MainActor
final class AccountSignOutTests: XCTestCase {

    /// Start every test credential-free.
    ///
    /// `AccountStore.init` restores from the Keychain, and the simulator's Keychain persists
    /// between runs — a store built in a test could otherwise come up signed in from whenever
    /// somebody last used the app on this simulator, and `refresh()` would then make a real network
    /// call to the live site. Purging locally is offline and costs nothing but a sign-out on that
    /// simulator.
    ///
    /// The registration latch and the flight marker are cleared for the same reason, on both sides
    /// of every test. `AccountStore()` with no arguments reads and writes this simulator's real
    /// latch (a device that shows a sign-in is back-filled at launch, and a sign-out releases it),
    /// and the UI tests and hand runs share the container.
    override func setUp() {
        super.setUp()
        RegistrationLatch.resetDeviceForTests()
        AccountGate.FlightMarker.resetForTests()
        AccountStore().clearLocalCredential()
    }

    override func tearDown() {
        RegistrationLatch.resetDeviceForTests()
        AccountGate.FlightMarker.resetForTests()
        super.tearDown()
    }

    /// A store with no stored credential. Every assertion below is about the published state and
    /// the pending flag, neither of which needs a session to exist.
    private func store(moving: Bool?) -> AccountStore {
        let store = AccountStore()
        if let moving { store.isMovingProvider = { moving } }
        return store
    }

    // MARK: The aircraft is moving

    func testAServerRefusalWhileMovingDoesNotSignThePilotOut() {
        let store = self.store(moving: true)
        store.discardCredentialWhenStopped()

        XCTAssertTrue(store.sessionEndedPendingLanding,
                      "the server's verdict has to be remembered, or landing forgets it")
    }

    func testTheVerdictSurvivesRepeatedRefusalsInTheAir() {
        let store = self.store(moving: true)
        store.discardCredentialWhenStopped()
        store.discardCredentialWhenStopped()
        store.discardCredentialWhenStopped()

        XCTAssertTrue(store.sessionEndedPendingLanding,
                      "every foreground transition refuses again; none of them may clear early")
    }

    // MARK: The aircraft is stopped

    func testAServerRefusalOnTheGroundSignsThePilotOutAtOnce() {
        let store = self.store(moving: false)
        store.discardCredentialWhenStopped()

        XCTAssertFalse(store.sessionEndedPendingLanding,
                       "nothing is pending once it has been applied")
        XCTAssertFalse(store.isSignedIn)
    }

    /// The deferred sign-out must land without the network. A pilot who lands somewhere with no
    /// signal still gets the verdict applied — it was reached in the air and needs no second ask.
    func testThePendingSignOutIsAppliedOnTheNextRefreshAfterStopping() async {
        let store = AccountStore()
        var moving = true
        store.isMovingProvider = { moving }

        store.discardCredentialWhenStopped()
        XCTAssertTrue(store.sessionEndedPendingLanding)

        moving = false
        await store.refresh()

        XCTAssertFalse(store.sessionEndedPendingLanding,
                       "the first refresh after the wheels stop applies what the server said")
    }

    func testARefreshStillInTheAirLeavesThePendingVerdictPending() async {
        let store = self.store(moving: true)
        store.discardCredentialWhenStopped()
        await store.refresh()

        XCTAssertTrue(store.sessionEndedPendingLanding,
                      "a refresh while moving must not be the thing that applies it")
    }

    // MARK: Polarity of an uninstrumented store

    /// Deliberately the opposite polarity to a missing *entitlement*, which is never read as paid.
    /// A missing motion reading means no flying surface ever reported anything — a desk, a
    /// simulator, this test — and reading that as "airborne" would make a revoked session
    /// un-revokable in any build that forgot to wire the provider up.
    func testAStoreWithNoMotionProviderTreatsItselfAsStopped() {
        let store = self.store(moving: nil)
        XCTAssertFalse(store.isMoving)

        store.discardCredentialWhenStopped()
        XCTAssertFalse(store.sessionEndedPendingLanding,
                       "with nothing reporting motion, the refusal applies immediately")
    }

    // MARK: The pilot's own choices are refused while moving, not deferred

    /// This used to be `testAnExplicitSignOutClearsEvenWhileMoving`, and asserted the opposite: the
    /// pilot asked, so it happened at once. That was right while an account was optional. Now a
    /// sign-out releases the registration, the next launch asks for an account again, and iOS
    /// restarting the app in the air is routine. So it is refused, and the pilot is told why.
    ///
    /// Refused, NOT routed through `discardCredentialWhenStopped()`: a sign-out held for later
    /// would land at some landing the pilot has forgotten asking for.
    func testAnExplicitSignOutIsRefusedWhileMoving() async {
        let store = self.store(moving: true)
        await store.signOut()

        XCTAssertEqual(store.errorMessage, AccountStore.waitUntilStopped,
                       "a button that does nothing has to say why")
        XCTAssertFalse(store.sessionEndedPendingLanding,
                       "refused, not deferred: nothing is left waiting for the wheels to stop")
        XCTAssertFalse(store.isWorking)
    }

    /// The half of the test above that needs a real credential to lose. An unsigned simulator
    /// build has no Keychain to put one in, so it skips there.
    func testARefusedSignOutKeepsTheCredential() async throws {
        let keychain = KeychainBox(service: "com.flycommsight.atctranscribe.account")
        keychain.set("session-token", string: "kept")
        defer { AccountStore().clearLocalCredential() }
        try XCTSkipIf(keychain.string("session-token") == nil, "no keychain on this host")

        let store = self.store(moving: true)
        await store.signOut()

        XCTAssertEqual(keychain.string("session-token"), "kept",
                       "a sign-out refused in motion must leave the session where it was")
    }

    func testDeletingTheAccountIsRefusedWhileMoving() async {
        let store = self.store(moving: true)
        let deleted = await store.deleteAccount()

        XCTAssertFalse(deleted)
        XCTAssertEqual(store.errorMessage, AccountStore.waitUntilStopped)
        XCTAssertFalse(store.isWorking)
    }

    /// On the ground the pilot's own sign-out is still immediate. No credential is stored, so this
    /// makes no network call.
    func testAnExplicitSignOutOnTheGroundTakesEffectAtOnce() async {
        let store = self.store(moving: false)
        await store.signOut()

        XCTAssertFalse(store.isSignedIn)
        XCTAssertNil(store.errorMessage, "nothing was refused")
        XCTAssertFalse(store.sessionEndedPendingLanding,
                       "the pilot asked; there is nothing left to defer")
        XCTAssertFalse(store.isWorking)
    }

    /// With no session there is nothing to delete with. It used to return false and say nothing.
    func testDeletingWithNoSessionSaysWhatToDo() async {
        let store = self.store(moving: false)
        let deleted = await store.deleteAccount()

        XCTAssertFalse(deleted)
        XCTAssertEqual(store.errorMessage, "Sign in again to delete your account.")
    }
}
